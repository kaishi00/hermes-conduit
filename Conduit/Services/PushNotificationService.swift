import Foundation
import UIKit
import UserNotifications
import os

private let pushTokenLogger = Logger(subsystem: "com.milim.relay", category: "PushToken")

/// A block observer that's removed when its owner goes away.
private final class NotificationObserverToken {
    var token: NSObjectProtocol?
    deinit { if let token { NotificationCenter.default.removeObserver(token) } }
}

struct ConduitNotificationTarget: Equatable, Identifiable {
    let profile: String?
    /// The bot's name in Hermes as the Bots list shows it (`profile_name`),
    /// for a call screen to name the caller; nil when Hermes gave it none or
    /// an older notifier didn't say. Never routes: `profile` does. Only calls
    /// read it, and a call's payload is the copy that carries it.
    let profileName: String?
    /// The runtime identity the notification names. Hermes notifications
    /// identify the live routing session; this is never treated as a durable
    /// conversation id on its own.
    let sessionId: String
    /// The durable conversation identity when the payload explicitly carries
    /// one (`stored_session_id`, or Hermes-native `session_key`). Optional:
    /// older notifier builds send routing only, and a nil value must degrade
    /// to alias resolution — never to reinterpreting the runtime id as
    /// durable.
    let durableSessionID: String?
    /// The opaque Conduit dashboard UUID the relay stamped onto the push
    /// (multi-server routing, #148). Nil for pre-dashboard relays and
    /// gateways.
    let dashboardID: UUID?
    /// The authenticated relay gateway's opaque id — the decision-routing
    /// discriminator. Retained with a pushed relay decision and echoed back
    /// when answering it, so same-id decisions parked by two gateways can
    /// never be cross-answered. Purely relay-routing metadata: it is NOT
    /// Conduit's saved-dashboard identity (that is `dashboardID`).
    let relayGatewayID: String?
    /// The payload carried a `dashboard_id` that is not a valid UUID. That
    /// identity cannot be matched to any saved dashboard, so routing must
    /// fail closed instead of degrading to the legacy unscoped route.
    let hasMalformedDashboardID: Bool
    let type: String?
    /// Structured decision content carried alongside a decision notification.
    /// Lets Conduit render an answerable card from the push payload alone when
    /// the one-shot gateway stream event was missed while the app was
    /// backgrounded. Nil for non-decision notifications.
    let decision: PendingDecisionPayload?
    /// The call a "Hermes wants to talk" notification carries (#449); nil
    /// for every other notification.
    let call: HermesCallRequest?
    /// Opened from a chat link (`conduit://session/<id>?profile=…&dashboard=…`),
    /// not a notification. Neither switches profile or dashboard while a call
    /// runs (`call == nil` decides that), since the switch would end the
    /// call: a chat link says to end it, as it can be tapped again then, and
    /// a notification, gone once tapped, opens when the call ends.
    let isChatLink: Bool
    /// The group room this Hermes hosts that a turn's reply, failure,
    /// background task or approval came from (`room.id`, notifier 0.150.1+):
    /// the tap opens the room, not the bot's hidden chat there that
    /// `sessionId` names (issue 2064). Nil for every other notification,
    /// and from an older notifier.
    let roomID: String?
    /// The words a reply push's Reply sent (issue 3607): sent in the chat
    /// once the route has opened it. Nil for a tap.
    var reply: String?
    /// The row a tap in All's list opened, read from Hermes for its own
    /// profile: once the route has switched to that profile, the open
    /// takes the chat as listed rather than waiting for that profile's
    /// list (the 115-row list took 2.6-2.8 s on Gridania). Its stored id
    /// goes in `durableSessionID` with it. Nil for a push and for a link
    /// from outside the list.
    var listedRow: SessionSummary?
    var id: String { "\(dashboardID?.uuidString ?? "none"):\(relayGatewayID ?? "nogw"):\(profile ?? "default"):\(sessionId):\(type ?? "")" }

    /// The clarify request id a question's decision card answers, when it
    /// carries one (nil for approvals and non-decision notifications).
    var decisionRequestID: String? { decision?.requestID }

    init(
        profile: String?,
        profileName: String? = nil,
        sessionId: String,
        durableSessionID: String? = nil,
        dashboardID: UUID? = nil,
        hasMalformedDashboardID: Bool = false,
        relayGatewayID: String? = nil,
        type: String?,
        decision: PendingDecisionPayload? = nil,
        call: HermesCallRequest? = nil,
        isChatLink: Bool = false,
        roomID: String? = nil
    ) {
        self.profile = profile
        self.profileName = profileName
        self.sessionId = sessionId
        self.durableSessionID = durableSessionID
        self.dashboardID = dashboardID
        self.hasMalformedDashboardID = hasMalformedDashboardID
        self.relayGatewayID = relayGatewayID
        self.type = type
        self.decision = decision
        self.call = call
        self.isChatLink = isChatLink
        self.roomID = roomID
    }

    /// The pushes that carry the room they open (the plugin's
    /// events.ROOM_KINDS). A room invite's room is another host's, and
    /// opens its join card instead.
    static let roomTypes: Set<String> = ["response.ready", "turn.failed", "background_task.finished", "approval.needed"]

    /// The room a routing payload names for one of `roomTypes`: its
    /// `room.id`, or the extension's flat `room_id` note (ReadChatHint).
    static func roomID(in payload: [String: Any], type: String?) -> String? {
        guard let type, roomTypes.contains(type) else { return nil }
        let raw = ((payload["room"] as? [String: Any])?["id"] as? String) ?? (payload["room_id"] as? String)
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Dashboard ownership gate for push routing (#148 / B3): a push originating
/// from dashboard A must never be processed against active dashboard B, even
/// when profile, session, and request ids all collide. Resolution is pure so
/// the collision matrix is exhaustively testable.
@MainActor
enum NotificationDashboardOwnership {
    enum Failure: Equatable {
        /// The payload named a dashboard UUID (valid or malformed) that no
        /// saved dashboard claims.
        case unrecognizedDashboard
        /// The payload carries no dashboard identity and more than one
        /// dashboard is saved: ownership cannot be established without
        /// guessing, so it fails closed.
        case unscopedPush
    }

    enum Outcome: Equatable {
        /// The push belongs to the active dashboard (or is a legacy unscoped
        /// push with at most one saved dashboard): route normally.
        case route
        /// The push belongs to another KNOWN saved dashboard: switch/connect
        /// that dashboard first; only after it is active may the decision be
        /// recorded or the session opened.
        case switchFirst(dashboardID: UUID)
        /// Ownership cannot be established: never open, never record.
        case failClosed(Failure)
    }

    static func resolve(
        targetDashboardID: UUID?,
        hasMalformedDashboardID: Bool,
        activeDashboardID: UUID?,
        savedDashboardIDs: [UUID],
        targetGatewayID: String? = nil,
        activeDashboardGatewayIDs: Set<String> = []
    ) -> Outcome {
        if hasMalformedDashboardID {
            return .failClosed(.unrecognizedDashboard)
        }
        // The push came from the host the active dashboard is signed in to:
        // that host told this dashboard its relay gateway id, over its
        // signed-in connection and only for a pairing with this iPhone. A
        // pairing bound to another saved entry for the same host (or to one
        // since removed) still belongs here, and switching away would tear
        // down the connection that can open it. The id comes from the relay
        // stamp, as `dashboard_id` does: the relay is already trusted to
        // route.
        if activeDashboardID != nil, let targetGatewayID,
           activeDashboardGatewayIDs.contains(targetGatewayID) {
            return .route
        }
        if let id = targetDashboardID {
            if id == activeDashboardID { return .route }
            if savedDashboardIDs.contains(id) { return .switchFirst(dashboardID: id) }
            return .failClosed(.unrecognizedDashboard)
        }
        // Legacy push without a dashboard identity: retain single-dashboard
        // compatibility, but never guess between several saved dashboards.
        return savedDashboardIDs.count <= 1
            ? .route
            : .failClosed(.unscopedPush)
    }
}

/// The structured card content for a decision notification. Approval is
/// session-keyed (`approval.respond { choice, session_id }`), so a payload
/// carrying the session key is fully answerable. Clarify is keyed by a
/// plugin-minted id (`conduit-push-…`) whose answers return through the push
/// relay rather than the gateway — the gateway's own clarify id is unreachable
/// to plugins (see the background-arrival design docs).
enum PendingDecisionPayload: Equatable, Codable {
    case approval(sessionKey: String, description: String, choices: [String])
    case clarify(requestId: String, question: String, choices: [String])
    /// Batch decision payload (current notifier): the full question set with
    /// gateway qids preserved. Consumed into the same `ClarifyActivity`
    /// batch model as native clarifies — no separate push card exists.
    case clarifyBatch(requestId: String, questions: [ClarifyQuestion])

    /// A question's request id; nil for an approval.
    var requestID: String? {
        switch self {
        case .approval: return nil
        case .clarify(let requestId, _, _), .clarifyBatch(let requestId, _): return requestId
        }
    }

    /// Request ids minted by the notifier plugin's clarify loop; answers to
    /// these route through the relay instead of `clarify.respond`.
    static let relayRequestPrefix = "conduit-push-"
}

/// A tap waiting for a call, as PushNotificationService keeps it across a
/// relaunch: what its open needs (a notification's, so it carries no call
/// and is no chat link), and when its wait began.
private struct WaitingTap: Codable {
    let profile: String?
    let profileName: String?
    let sessionId: String
    let durableSessionID: String?
    let dashboardID: UUID?
    let relayGatewayID: String?
    let type: String?
    let decision: PendingDecisionPayload?
    /// Absent from a tap kept by an older build.
    let roomID: String?
    /// A Reply's words (issue 3607); absent from a plain tap and an older build's.
    var reply: String? = nil
    let waitingSince: Date
}

/// Quiet for today's retry waiting for a call, kept across a relaunch as a
/// `WaitingTap` is: where it's for, and when it was pressed.
private struct WaitingPulseQuiet: Codable {
    let dashboardID: String?
    let gatewayID: String?
    let waitingSince: Date
}

/// Relay + paired-plugin compatibility state (`GET /v1/meta`), rendered in
/// Settings > Notifications so users can see when the notifier plugin or the
/// relay needs an update for decision cards to work. Capability flags (not
/// version parsing) drive the checks; a relay without the endpoint (older or
/// self-hosted pre-0.2) surfaces as `nil` and renders an unknown state.
struct RelayMetaInfo: Decodable, Equatable {
    struct Gateway: Decodable, Equatable, Identifiable {
        let id: String
        let name: String
        let pluginVersion: String?
        let pluginCapabilities: [String]
        let lastEventAt: String?
        /// The opaque Conduit dashboard UUID this gateway's pairing is bound
        /// to (#148). Nil for gateways paired through a pre-dashboard relay —
        /// their pushes arrive unscoped and routing applies the legacy
        /// single-dashboard compatibility rule.
        let dashboardID: String?

        var supportsApprovalCards: Bool { pluginCapabilities.contains("approval-decisions") }
        var supportsClarifyCards: Bool { pluginCapabilities.contains("clarify-loop") }

        /// A gateway that has sent events but never reported a plugin version
        /// runs a pre-0.2 notifier — every 0.2+ event carries the version, so
        /// any version-less event is one. Only this evidence justifies the
        /// update prompt; a gateway that has sent nothing stays "waiting".
        var hasSentEventsButNeverReported: Bool { pluginVersion == nil && lastEventAt != nil }

        enum CodingKeys: String, CodingKey {
            case id
            case name
            case pluginVersion = "plugin_version"
            case pluginCapabilities = "plugin_capabilities"
            case lastEventAt = "last_event_at"
            case dashboardID = "dashboard_id"
        }
    }

    let version: String
    let capabilities: [String]
    let gateways: [Gateway]
    /// The ids of gateway rows that didn't decode whole: they're still
    /// paired, so a removed dashboard's pairing waiting to go isn't taken
    /// for gone (issue 2811).
    var undecodedGatewayIDs: Set<String> = []
    /// A row that isn't an object stops the read, so the rows after it are
    /// unknown: nothing is taken for gone from a list cut short.
    var gatewayListIsPartial = false

    var supportsDecisionCards: Bool { capabilities.contains("decisions") }
    /// The relay sends the agent's on-demand locate to a location push token.
    var supportsLocationPush: Bool { capabilities.contains("location-push") }
    /// The phone can drop one of its own pairings (relay 0.28+).
    var supportsDeviceGatewayRemoval: Bool { capabilities.contains("device-gateway-removal") }

    /// One malformed gateway record must not hide the whole section: decode
    /// gateway rows lossily so a single incompatible record degrades to just
    /// its row while the relay and other gateways still render.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        capabilities = try container.decode([String].self, forKey: .capabilities)
        var gateways: [Gateway] = []
        var undecoded: Set<String> = []
        var partial = false
        var array = try container.nestedUnkeyedContainer(forKey: .gateways)
        while !array.isAtEnd {
            if let gateway = try? array.decode(Gateway.self) {
                gateways.append(gateway)
            } else if let row = try? array.decode(GatewayID.self) {
                undecoded.insert(row.id)
            } else if (try? array.decode(Empty.self)) == nil {
                // Not an object at all: a failed decode doesn't move past
                // it, so the rest can't be read (#2864 review).
                partial = true
                break
            }
        }
        self.gateways = gateways
        undecodedGatewayIDs = undecoded
        gatewayListIsPartial = partial
    }

    private struct Empty: Decodable {}
    private struct GatewayID: Decodable { let id: String }

    private enum CodingKeys: String, CodingKey {
        case version
        case capabilities
        case gateways
    }
}

/// The relay's gateway list sorted by dashboard for Settings > Notifications.
/// The relay lists every gateway paired with this iPhone, across all saved
/// dashboards, so showing the list as-is reads another dashboard's notifier
/// as this one's. Sorting uses the same ownership rule push routing applies,
/// so each row says what a push from that pairing would actually do.
struct NotificationDashboardPairings: Equatable {
    /// Pairings whose pushes route to the active dashboard.
    private(set) var thisDashboard: [RelayMetaInfo.Gateway] = []
    /// Pairings from before dashboard scoping while several dashboards are
    /// saved: their pushes fail closed until they are paired again.
    private(set) var unscoped: [RelayMetaInfo.Gateway] = []
    /// Pairings that belong to another saved dashboard.
    private(set) var otherDashboardsCount = 0
    /// Pairings bound to a dashboard no longer saved on this iPhone (or a
    /// malformed binding): routing fails them closed, and there is nothing
    /// to switch to.
    private(set) var unrecognizedCount = 0

    /// Pairings are judged against the selected dashboard. With none
    /// selected (it was just removed) there is nothing to judge them
    /// against: routing's one-dashboard fallback would otherwise list a
    /// legacy pairing as the selected dashboard's, and "your other
    /// dashboards" would be relative to nothing. Nothing is listed or counted.
    @MainActor
    init(
        gateways: [RelayMetaInfo.Gateway],
        activeDashboardID: UUID?,
        savedDashboardIDs: [UUID],
        activeDashboardGatewayIDs: Set<String> = []
    ) {
        guard activeDashboardID != nil else { return }
        for gateway in gateways {
            // Parsed like a push payload's `dashboard_id`: blank is unscoped,
            // anything else that isn't a UUID is malformed.
            let raw = gateway.dashboardID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let dashboardID = UUID(uuidString: raw)
            let outcome = NotificationDashboardOwnership.resolve(
                targetDashboardID: dashboardID,
                hasMalformedDashboardID: !raw.isEmpty && dashboardID == nil,
                activeDashboardID: activeDashboardID,
                savedDashboardIDs: savedDashboardIDs,
                targetGatewayID: gateway.id,
                activeDashboardGatewayIDs: activeDashboardGatewayIDs
            )
            switch outcome {
            case .route:
                thisDashboard.append(gateway)
            case .failClosed(.unscopedPush):
                unscoped.append(gateway)
            case .switchFirst:
                otherDashboardsCount += 1
            case .failClosed(.unrecognizedDashboard):
                unrecognizedCount += 1
            }
        }
    }
}

/// Live guest protection for a relay sweep: reads the app's real store (never a
/// temporary store that could apply/consume pending removals) and refreshes the
/// key snapshot whenever the store changed, so a registration completing between
/// awaited DELETEs is checked against its live record and key.
@MainActor
final class GuestPairingProtection {
    private let store: GuestAccessStore
    private let readKeys: () -> [E2EKeyRecord]?
    private var guests: [GuestAccess]
    private var unreadable: Bool
    private var keys: [E2EKeyRecord]?
    private var registering: Set<UUID>?

    init(store: GuestAccessStore, readKeys: @escaping () -> [E2EKeyRecord]?) {
        self.store = store
        self.readKeys = readKeys
        self.guests = store.all
        self.unreadable = store.unreadable
    }

    func protected(_ gateways: [RelayMetaInfo.Gateway], registering: Set<UUID>, removed: Set<String>,
                   now: Date = Date()) -> Set<String> {
        if keys == nil || store.all != guests || store.unreadable != unreadable || self.registering != registering {
            guests = store.all
            unreadable = store.unreadable
            self.registering = registering
            keys = readKeys()
        }
        return RemovedDashboardPairings.protectedGuestGateways(
            gateways, guests: store, registering: registering, removed: removed,
            readKeys: { keys }, now: now
        )
    }
}

/// Which of this iPhone's relay pairings belong to dashboards removed from
/// it, so Conduit drops them at the relay and their hosts' pushes stop. A
/// host can't be told: it's signed out of at removal, and may never be
/// reachable again.
enum RemovedDashboardPairings {
    /// How long a record whose notification registration started and died before
    /// saving its key shields a fresh relay gateway. Bounded so an abandoned
    /// claim is eventually dropped instead of living on the synthetic binding.
    static let guestRegistrationWindow: TimeInterval = 300

    /// During registration only the synthetic binding is known. Once claimed, protect
    /// the exact active gateway so a failed Off, rollback or old key can be swept later.
    @MainActor
    static func protectedGuestGateways(_ gateways: [RelayMetaInfo.Gateway], guests: GuestAccessStore,
                                       registering: Set<UUID>, removed: Set<String>, readKeys: () -> [E2EKeyRecord]?,
                                       now: Date = Date()) -> Set<String> {
        let active = guests.all.filter { $0.pushKid != nil && $0.pushDashboardID != nil }
        let interrupted = guests.all.filter { access in
            guard access.pushKid == nil, let started = access.pushStartedAt else { return false }
            let age = now.timeIntervalSince(started)
            return age >= 0 && age < guestRegistrationWindow
        }
        let keys: [E2EKeyRecord]? = active.isEmpty ? [] : readKeys()
        var protected = Set<String>()
        for gateway in gateways {
            let raw = gateway.dashboardID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let id = UUID(uuidString: raw) else { continue }
            // A locked guest store makes only unknown bindings ambiguous, not a
            // gateway explicitly reported by a removed dashboard. With a readable
            // guest store but locked keys, defer only its active bindings.
            let unknown = guests.unreadable && !removed.contains(gateway.id)
            if registering.contains(id) || interrupted.contains(where: { $0.pushDashboardID == id })
                || unknown || active.contains(where: { access in
                guard access.pushDashboardID == id else { return false }
                guard let keys else { return true }
                return keys.contains { $0.kid == access.pushKid && $0.gatewayID == gateway.id }
            }) {
                protected.insert(gateway.id)
            }
        }
        return protected
    }

    /// A pairing bound to a dashboard no longer saved, or one a removed
    /// dashboard's host reported (`removedGatewayIDs`: a pairing from before
    /// dashboard binding has only that). Never one bound to a saved
    /// dashboard or reported by a saved dashboard's host (two entries for
    /// one host). `savedDashboardIDs` must come from a list read for sure:
    /// before the first unlock an empty one isn't a removal. A malformed
    /// binding isn't a dashboard's, so it stays.
    static func toDrop(
        gateways: [RelayMetaInfo.Gateway],
        savedDashboardIDs: Set<UUID>,
        savedGatewayIDs: Set<String>,
        removedGatewayIDs: Set<String>
    ) -> [String] {
        gateways.compactMap { gateway in
            guard !gateway.id.isEmpty, !savedGatewayIDs.contains(gateway.id) else { return nil }
            let raw = gateway.dashboardID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let dashboardID = UUID(uuidString: raw) {
                return savedDashboardIDs.contains(dashboardID) ? nil : gateway.id
            }
            return raw.isEmpty && removedGatewayIDs.contains(gateway.id) ? gateway.id : nil
        }
    }

    /// Whether `gateway`, listed for dropping when a sweep read the relay,
    /// still goes now: asked again just before its DELETE, with the
    /// dashboards saved and the gateways their hosts reported by then.
    static func stillDrops(
        _ gateway: RelayMetaInfo.Gateway,
        savedDashboardIDs: Set<UUID>,
        savedGatewayIDs: Set<String>,
        removedGatewayIDs: Set<String>
    ) -> Bool {
        !toDrop(gateways: [gateway], savedDashboardIDs: savedDashboardIDs,
                savedGatewayIDs: savedGatewayIDs, removedGatewayIDs: removedGatewayIDs).isEmpty
    }

    /// The waiting removed pairings a sweep forgets: the ones gone from the
    /// relay's list, and any id that isn't the relay's own, which could never
    /// be dropped and would keep every sweep reading the list again (#2864
    /// review). One still listed for dropping is kept, and so is a row the
    /// list had but that didn't decode (issue 2811). A list cut short by a
    /// row that isn't an object shows nothing gone (#2875, issue 2878).
    static func forgotten(
        removed: Set<String>,
        toDrop: [String],
        undecoded: Set<String>,
        listPartial: Bool
    ) -> Set<String> {
        let gone = listPartial ? Set<String>() : removed.subtracting(toDrop).subtracting(undecoded)
        return gone.union(removed.filter { !isRelayGatewayID($0) })
    }

    /// An id the relay gives a gateway: a UUID's characters only, so it's
    /// one path segment and never `.` or `..` (issue 2811).
    static func isRelayGatewayID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 80 && id.allSatisfy { $0 == "-" || $0.isHexDigit && $0.isASCII }
    }
}

/// Transport policy for the user-configurable relay URL. The pairing
/// credential is a bearer secret: it is only sent over HTTPS, with one
/// clearly bounded exception — plain HTTP to a loopback host, where the
/// credential never leaves the machine (self-hosted local relay
/// development). Arbitrary cleartext relays are refused rather than
/// silently allowed.
enum RelayTransportPolicy {
    static func allowsCredentialTransport(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "https" { return true }
        if scheme == "http", let host = url.host?.lowercased() {
            return host == "localhost" || host == "127.0.0.1" || host == "::1"
        }
        return false
    }
}

/// MainActor-scoped like the identity index it consults; every caller
/// (AppState routing, notification handling, tests) already runs there.
@MainActor
enum NotificationSessionResolver {
    /// How a notification's routing identity was resolved to the conversation
    /// it opens. The basis is diagnostics vocabulary: it names the evidence
    /// source that decided the route, never the conversation's content.
    enum RouteBasis: Equatable {
        /// The payload explicitly carried the durable id.
        case explicitDurable
        /// A live catalog row positively contains the runtime id.
        case catalogAlias
        /// The shared identity index holds a positively confirmed mapping.
        case confirmedAlias
        /// No positive durable evidence exists. The notification's own
        /// runtime id is resumed directly — the legacy behavior, and the
        /// only id this route may name: an unknown runtime identity is never
        /// reinterpreted as some other conversation's durable id.
        case legacyRuntime
    }

    struct Route: Equatable {
        /// The id a `session.resume` should address.
        let resumeTargetID: String
        /// The positively established durable identity, when one exists.
        let durableSessionID: String?
        let basis: RouteBasis
    }

    /// Resolves a notification target to the conversation it should open.
    ///
    /// Priority is the evidence hierarchy: an explicit durable id outranks
    /// everything; a live catalog row containing the runtime id is next (the
    /// freshest positive alias evidence); the confirmed identity index
    /// fills the gap a stale or omitted catalog leaves; and only when NO
    /// positive durable evidence exists does the raw runtime id flow
    /// through. There is deliberately no newest-chat, ordering, or
    /// similarity fallback: a notification can only ever open the
    /// conversation its payload named.
    static func route(
        target: ConduitNotificationTarget,
        catalog: [SessionSummary],
        identityIndex: ConversationIdentityIndex,
        profile: String
    ) -> Route {
        let runtimeID = target.sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        if let durable = target.durableSessionID?
            .trimmingCharacters(in: .whitespacesAndNewlines), !durable.isEmpty {
            return Route(
                resumeTargetID: durable,
                durableSessionID: durable,
                basis: .explicitDurable
            )
        }
        // Catalog rows are scoped like the rest of identity resolution: an
        // explicitly labeled foreign-profile row never routes this profile's
        // notification (nil stays caller-scoped).
        if let row = catalog.first(where: { row in
            if let rowProfile = row.profile?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
               !rowProfile.isEmpty,
               rowProfile != profile.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                return false
            }
            return row.id == runtimeID || row.alternateIds.contains(runtimeID)
        }) {
            let durable = (row.storedSessionId ?? row.id)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return Route(
                resumeTargetID: durable,
                durableSessionID: durable,
                basis: .catalogAlias
            )
        }
        if let confirmed = identityIndex.durableID(forRuntime: runtimeID, profile: profile) {
            return Route(
                resumeTargetID: confirmed,
                durableSessionID: confirmed,
                basis: .confirmedAlias
            )
        }
        return Route(
            resumeTargetID: runtimeID,
            durableSessionID: nil,
            basis: .legacyRuntime
        )
    }
}

struct ConduitNotificationPreferences: Codable, Equatable {
    var enabled = true
    var approvalNeeded = true
    var inputNeeded = true
    var responseReady = true
    var turnFailed = true
    var backgroundTaskFinished = true
    var completionSound = true
    /// Sound for approval.needed / input.needed pushes. Those wait on the
    /// user (approvals time out and fail closed), so they chime by default.
    var attentionSound = true
    var showPreviews = false
    /// The chat's title and the profile without the reply's words, when
    /// `showPreviews` is off (#1415). See `detail`. On for a new
    /// registration (Eric, 2026-11-29); a stored one keeps its level
    /// (issue 3592).
    var showChatNames = true
    /// Independent of `showPreviews`: controls whether pushes carry structured
    /// decision content (answerable approval cards). Defaults on because the
    /// feature's audience is exactly the approval-gate crowd; privacy-focused
    /// users can turn just this off.
    var decisionCards = true
    /// Invites to rooms from people you've linked with (Linked Rooms). The
    /// relay keeps them off until a Conduit that shows them turns them on:
    /// an older one would show an invite as a reply.
    var roomInvite = true
    /// New reports in Inbox feeds (plugin 0.258+, relay 0.31+), each feed
    /// with its own push level. Off on the relay until a Conduit that opens
    /// them turns it on, as room invites are.
    var feedReport = true
    /// The sound Conduit's notifications play (NotificationSound): the
    /// relay names its file in each push's `sound`. A relay from before it
    /// drops the key and plays iOS's own, except on sealed pushes, which the
    /// extension gives the pick itself.
    var sound: NotificationSound = .system

    enum CodingKeys: String, CodingKey {
        case enabled
        case approvalNeeded = "approval_needed"
        case inputNeeded = "input_needed"
        case responseReady = "response_ready"
        case turnFailed = "turn_failed"
        case backgroundTaskFinished = "background_task_finished"
        case completionSound = "completion_sound"
        case attentionSound = "attention_sound"
        case showPreviews = "show_previews"
        case showChatNames = "show_chat_names"
        case decisionCards = "decision_cards"
        case roomInvite = "room_invite"
        case feedReport = "feed_report"
        case sound = "notification_sound"
    }
}

extension ConduitNotificationPreferences {
    /// Decoding must tolerate registrations persisted by older builds, which
    /// predate later-added keys — a `keyNotFound` failure would make the
    /// `try?` in the init drop the whole stored registration and silently
    /// disable push for an upgrading user. Every key falls back to its
    /// default when absent, except `show_chat_names`: a registration that
    /// predates it was Generic, and stays Generic (issue 3592: an old
    /// Generic pick can't be told from an unpicked one, so neither is
    /// raised to Chat names). (Declared in an extension so
    /// the synthesized `init()` is preserved.)
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        approvalNeeded = try container.decodeIfPresent(Bool.self, forKey: .approvalNeeded) ?? true
        inputNeeded = try container.decodeIfPresent(Bool.self, forKey: .inputNeeded) ?? true
        responseReady = try container.decodeIfPresent(Bool.self, forKey: .responseReady) ?? true
        turnFailed = try container.decodeIfPresent(Bool.self, forKey: .turnFailed) ?? true
        backgroundTaskFinished = try container.decodeIfPresent(Bool.self, forKey: .backgroundTaskFinished) ?? true
        completionSound = try container.decodeIfPresent(Bool.self, forKey: .completionSound) ?? true
        attentionSound = try container.decodeIfPresent(Bool.self, forKey: .attentionSound) ?? true
        showPreviews = try container.decodeIfPresent(Bool.self, forKey: .showPreviews) ?? false
        showChatNames = try container.decodeIfPresent(Bool.self, forKey: .showChatNames) ?? false
        decisionCards = try container.decodeIfPresent(Bool.self, forKey: .decisionCards) ?? true
        roomInvite = try container.decodeIfPresent(Bool.self, forKey: .roomInvite) ?? true
        feedReport = try container.decodeIfPresent(Bool.self, forKey: .feedReport) ?? true
        // A sound this build doesn't know (a newer build's, downgraded) is iOS's own.
        sound = (try? container.decodeIfPresent(String.self, forKey: .sound)).flatMap { $0 }.flatMap(NotificationSound.init(rawValue:)) ?? .system
    }
}

/// How much a notification says (#1415): Settings > Notifications' "Show in
/// notifications". Stored as the relay's two flags, so a relay without
/// `show_chat_names` treats Chat names as Generic.
enum NotificationDetail: CaseIterable {
    /// Only what happened: "Response ready".
    case generic
    /// The chat's title and the profile, none of Hermes' words.
    case chatNames
    /// The chat's title, the profile and what Hermes said.
    case previews

    var title: String {
        switch self {
        case .generic: return AppLocalization.string("Generic", table: .notifications)
        case .chatNames: return AppLocalization.string("Chat names", table: .notifications)
        case .previews: return AppLocalization.string("Full previews", table: .notifications)
        }
    }

    var caption: String {
        switch self {
        case .generic: return AppLocalization.string("Notifications say only what happened, like “Response ready”.", table: .notifications)
        case .chatNames: return AppLocalization.string("Notifications name the chat, project, scheduled job or workstream they come from, and the bot, without what Hermes said.", table: .notifications)
        case .previews: return AppLocalization.string("Notifications name the chat, project, scheduled job or workstream they come from, and the bot, and show what Hermes said. An approval shows its command, so you can approve it from the notification.", table: .notifications)
        }
    }
}

extension ConduitNotificationPreferences {
    var detail: NotificationDetail {
        get { showPreviews ? .previews : showChatNames ? .chatNames : .generic }
        set {
            showPreviews = newValue == .previews
            showChatNames = newValue != .generic
        }
    }
}

extension NotificationSharedSettings {
    /// What the Notification Service Extension reads to decide how much a
    /// decrypted push shows. Chat names goes first, so a push read between
    /// the two writes never shows more than the level it leaves when going
    /// down, nor more than the level it goes to when going up.
    static func mirror(_ preferences: ConduitNotificationPreferences) {
        showChatNames = preferences.showChatNames
        showPreviews = preferences.showPreviews
        notificationSoundName = preferences.sound.rawValue
    }
}

@MainActor
final class PushNotificationService: ObservableObject {
    static let shared = PushNotificationService(keptTaps: .standard)

    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @Published private(set) var isWorking = false
    /// A pairing with a host is running (the button or the automatic one).
    @Published private(set) var isPairing = false
    @Published private(set) var lastError: String?
    @Published private(set) var pairingCode: String?
    @Published private(set) var pairingExpiry: String?
    @Published private(set) var pendingTarget: ConduitNotificationTarget?
    /// Replied-to pushes whose route a newer tap replaced before their
    /// words went: ConduitApp keeps them in their chats' drafts
    /// (`takeReplacedReplies`), whether or not their route was running.
    @Published private(set) var replacedReplies: [ConduitNotificationTarget] = []
    /// A tapped invite to a room (Linked Rooms), waiting for ConduitApp to
    /// open its join card.
    @Published private(set) var pendingRoomInvite: RoomInviteTarget?
    /// A tapped `feed.report` push: the report it opens (Inbox feeds).
    @Published private(set) var pendingFeedReport: FeedReportTarget?
    @Published private(set) var navigationAttempt = 0
    /// The pending tap's open stopped for a call it would have ended: it
    /// waits, however long the call lasts, and opens once it has ended,
    /// unless a newer tap replaces it. It's kept in `keptTaps` meanwhile,
    /// so it waits again after a relaunch (`restoreWaitingTap`).
    @Published private(set) var pendingRouteAwaitsCall = false
    /// Quiet for today's retry, tapped during a call when its push is from
    /// another saved dashboard: the switch would end the call, so it waits
    /// for the call to end, as a tapped notification does, kept across a
    /// relaunch the same way (`restoreWaitingPulseQuiet`). A newer tap
    /// replaces it, and it replaces a tap that waits.
    @Published private(set) var pendingPulseQuiet: PulseQuietTarget?
    /// When the waiting retry was pressed: it's for that day only.
    private var pendingPulseQuietSince: Date?
    /// Starts the retry's wait over each time a call stops it.
    @Published private(set) var pulseQuietAttempt = 0
    @Published var preferences = ConduitNotificationPreferences() {
        // The Notification Service Extension decides whether a decrypted
        // push shows its real text; it reads this from the App Group.
        didSet { NotificationSharedSettings.mirror(preferences) }
    }
    /// Relay gateways this iPhone holds an end-to-end encryption key for
    /// (#431). Settings > Notifications marks those pairings encrypted.
    @Published private(set) var encryptedGatewayIDs: Set<String> = []
    /// What each host last said about its key (`GET /e2e`), so the padlock
    /// only shows when the host holds the same key as this iPhone.
    @Published private(set) var encryptionConfirmations: [String: EncryptionConfirmation] = PushNotificationService.loadEncryptionConfirmations()
    /// Settings > Notifications > Rotate: the next provisioning run gives
    /// every pairing that can rotate a new key.
    private var rotationRequested = false
    /// Inline rotations whose reply didn't arrive, by gateway: the host
    /// answers a resend with the same reply, so the new key isn't lost.
    private var pendingRotations: [String: NotificationKeyRotation.Pending] = [:]
    /// Pairings whose host took an inline rotation this iPhone verified but
    /// couldn't save to the Keychain. The rotation stays pending, so the next
    /// connect asks the host again; until then Settings > Notifications says
    /// so instead of showing a padlock for a key the host no longer uses.
    @Published private(set) var unsavedRotationGatewayIDs: Set<String> = []
    @Published private(set) var relayMeta: RelayMetaInfo? {
        // Plaintext from a pairing this iPhone has never seen listed isn't
        // trusted once it holds an encryption key (#431). Kept on failure.
        didSet {
            guard let relayMeta else { return }
            // A relay that sends locates now (or no longer) gets the token.
            if relayMeta.supportsLocationPush != oldValue?.supportsLocationPush { queueRegistrationUpdate() }
            NotificationSharedSettings.knownGatewayIDs = NotificationE2E.knownGatewayIDs(
                listed: Set(relayMeta.gateways.map(\.id)),
                previous: NotificationSharedSettings.knownGatewayIDs,
                // Keys that can't be read count as held.
                holdsKeys: NotificationSharedSettings.keysProvisioned || Self.e2eKeyStore.readRecords()?.isEmpty != true
            )
        }
    }
    @Published private(set) var isFetchingMeta = false
    /// The last metadata fetch didn't get an answer (`relayMeta` keeps the
    /// one before, if any).
    @Published private(set) var relayMetaFetchFailed = false
    /// The relay answered 404 to `/v1/meta` (it predates version reporting),
    /// so returning to the front doesn't ask it again.
    private var relayLacksMetaRoute = false
    /// The relay refused this iPhone's own credential (its 401
    /// `unauthorized`): it no longer knows this installation, though it
    /// answers. Conduit registers again by itself (`registerAgainAfterRelayForgot`);
    /// Settings > Notifications says so while that hasn't worked.
    @Published private(set) var relayForgotRegistration = false
    /// Registering again after the relay forgot this iPhone happens once a
    /// launch: a relay that forgets the new installation too is left to
    /// Settings (turning notifications off and on).
    private var registeredAgainThisLaunch = false
    /// Runs after Conduit registered again by itself, so this dashboard's
    /// profiles pair with the new installation now rather than on the next
    /// connect (set at launch, as turning notifications on does it).
    var onRegisteredAgain: (@MainActor () async -> Void)?
    /// The installation the relay forgot, after Conduit registered again
    /// this launch: each profile's pairing with it can only be refused now,
    /// and while it's the main one calls would ring nothing, so the
    /// automatic pairing removes it once the new one is paired.
    private(set) var forgottenInstallationID: String?
    /// Set after this phone moves to a different relay: pairings live on
    /// the relay, so every Hermes profile has to pair again.
    @Published private(set) var relayNotice: String?

    /// Relay decision-routing discriminators retained from parsed pushes:
    /// request id → the authenticated relay gateway id the push arrived
    /// from. Answering a parked decision echoes this back so two gateways
    /// holding same-id decisions can never be cross-answered. Session-only:
    /// a card restored after relaunch answers through the relay's legacy
    /// resolution (unambiguous → answered; ambiguous → fail closed).
    static let relayGatewayIDsLimit = 256
    private var relayGatewayIDsByRequestID: [String: String] = [:]
    private var relayGatewayIDOrder: [String] = []

    var cachedRelayGatewayIDCount: Int { relayGatewayIDsByRequestID.count }

    private func recordRelayGatewayID(_ gatewayID: String, forRequestID requestID: String) {
        relayGatewayIDsByRequestID[requestID] = gatewayID
        relayGatewayIDOrder.removeAll { $0 == requestID }
        relayGatewayIDOrder.append(requestID)
        while relayGatewayIDOrder.count > Self.relayGatewayIDsLimit {
            let evicted = relayGatewayIDOrder.removeFirst()
            relayGatewayIDsByRequestID.removeValue(forKey: evicted)
        }
    }

    /// The discriminator to echo for this request id, if one was retained.
    func relayGatewayID(forRequestID requestID: String) -> String? {
        relayGatewayIDsByRequestID[requestID] ?? Self.encryptedDecisionGatewayIDs()[requestID]
    }

    /// Encrypted decisions keep their gateway across relaunches: the answer
    /// has to be sealed for that pairing, and plaintext is rejected. Kept
    /// from verified pushes, and from question cards drawn from a Needs you
    /// row whose gateway this iPhone holds a current key for (issue 2683);
    /// newest last, capped.
    static let encryptedDecisionGatewaysKey = "conduit.e2e.decisionGateways"
    private static let encryptedDecisionGatewaysLimit = 64

    private static func encryptedDecisionGatewayIDs() -> [String: String] {
        let pairs = UserDefaults.standard.array(forKey: encryptedDecisionGatewaysKey) as? [[String]] ?? []
        var map: [String: String] = [:]
        for pair in pairs where pair.count == 2 { map[pair[0]] = pair[1] }
        return map
    }

    private func persistEncryptedGatewayID(for target: ConduitNotificationTarget) {
        guard let gatewayID = target.relayGatewayID else { return }
        let requestID: String
        switch target.decision {
        case .clarify(let id, _, _): requestID = id
        case .clarifyBatch(let id, _): requestID = id
        default: return
        }
        Self.persistEncryptedGatewayID(gatewayID, requestID: requestID)
    }

    /// A question's card drawn in the chat from its Needs you row (issue
    /// 2556) came from no push, so nothing retained its gateway, and its
    /// answer went out unsealed, which an encrypted pairing refuses (issue
    /// 2683). The chat hands over the gateway its host names for the
    /// profile; a push's own, when one arrived, stays. Kept across
    /// relaunches when the pairing is encrypted, as a push's is.
    /// Where each row-drawn card's question was listed: its answer is
    /// refused rather than sent unsealed when, at the send, its pairing
    /// has no key on this iPhone while the profile has one under another
    /// gateway, or the keys can't be read (issue 2692).
    struct RowCardSealContext: Equatable, Sendable {
        let gatewayID: String
        let dashboardID: UUID?
        let profile: String
    }
    static let rowCardSealContextsLimit = 64
    private var rowCardSealContexts: [String: RowCardSealContext] = [:]
    private var rowCardSealContextOrder: [String] = []

    var cachedRowCardSealContextCount: Int { rowCardSealContexts.count }

    private func recordRowCardSealContext(_ context: RowCardSealContext, forRequestID requestID: String) {
        rowCardSealContexts[requestID] = context
        rowCardSealContextOrder.removeAll { $0 == requestID }
        rowCardSealContextOrder.append(requestID)
        while rowCardSealContextOrder.count > Self.rowCardSealContextsLimit {
            let evicted = rowCardSealContextOrder.removeFirst()
            rowCardSealContexts.removeValue(forKey: evicted)
        }
    }

    /// Kept across relaunches, so a card restored with its chat is
    /// refused the same before its wait is read again; newest last, capped.
    static let rowCardSealContextsKey = "conduit.e2e.rowCardSealContexts"

    func rowCardSealContext(forRequestID requestID: String) -> RowCardSealContext? {
        rowCardSealContexts[requestID] ?? Self.savedRowCardSealContext(forRequestID: requestID)
    }

    /// The kept copy, which a card restored at relaunch is refused by.
    static func savedRowCardSealContext(forRequestID requestID: String) -> RowCardSealContext? {
        let rows = UserDefaults.standard.array(forKey: rowCardSealContextsKey) as? [[String]] ?? []
        guard let row = rows.last(where: { $0.count == 4 && $0[0] == requestID }) else { return nil }
        return RowCardSealContext(gatewayID: row[1], dashboardID: UUID(uuidString: row[2]), profile: row[3])
    }

    static func persistRowCardSealContext(_ context: RowCardSealContext, requestID: String) {
        var rows = (UserDefaults.standard.array(forKey: rowCardSealContextsKey) as? [[String]] ?? [])
            .filter { $0.count == 4 && $0[0] != requestID }
        rows.append([requestID, context.gatewayID, context.dashboardID?.uuidString ?? "", context.profile])
        UserDefaults.standard.set(Array(rows.suffix(encryptedDecisionGatewaysLimit)), forKey: rowCardSealContextsKey)
    }

    func retainRelayGatewayID(_ gatewayID: String, forRequestID requestID: String, sealContext: RowCardSealContext? = nil) {
        if let sealContext, rowCardSealContexts[requestID] != sealContext {
            recordRowCardSealContext(sealContext, forRequestID: requestID)
            Self.persistRowCardSealContext(sealContext, requestID: requestID)
        }
        guard relayGatewayID(forRequestID: requestID) == nil else { return }
        recordRelayGatewayID(gatewayID, forRequestID: requestID)
        if Self.keepsGatewayAcrossRelaunch(gatewayID, installationID: installationID, records: Self.e2eKeyStore.records()) {
            Self.persistEncryptedGatewayID(gatewayID, requestID: requestID)
        }
    }

    /// Whether a row-drawn card's gateway is kept across relaunches: only
    /// for a pairing this iPhone holds a current key for, whose answers
    /// must be sealed; a plaintext pairing's stays for the session.
    nonisolated static func keepsGatewayAcrossRelaunch(_ gatewayID: String, installationID: String?, records: [E2EKeyRecord]) -> Bool {
        NotificationE2E.currentRecord(gatewayID: gatewayID, installationID: installationID, records: records) != nil
    }

    static func persistEncryptedGatewayID(_ gatewayID: String, requestID: String) {
        var pairs = (UserDefaults.standard.array(forKey: encryptedDecisionGatewaysKey) as? [[String]] ?? [])
            .filter { $0.count == 2 && $0[0] != requestID }
        pairs.append([requestID, gatewayID])
        UserDefaults.standard.set(Array(pairs.suffix(encryptedDecisionGatewaysLimit)), forKey: encryptedDecisionGatewaysKey)
    }

    /// The respond body for a relay decision answer: answer, optional batch
    /// question scoping, and the retained gateway discriminator. Static so
    /// the wire contract is testable without the singleton.
    static func respondBody(
        requestID: String,
        answer: String,
        questionID: String? = nil,
        relayGatewayID: String?
    ) -> [String: String] {
        var body = ["answer": answer]
        if let questionID { body["question_id"] = questionID }
        if let relayGatewayID { body["gateway_id"] = relayGatewayID }
        return body
    }

    nonisolated static let relayURLDefaultsKey = "conduit.relayURL"
    /// Upstream's shared relay.
    nonisolated static let upstreamRelayURL = URL(string: "https://push.milim.dev")!
    /// The Info.plist key carrying the build's `CONDUIT_DEFAULT_RELAY_URL`.
    nonisolated static let defaultRelayInfoKey = "ConduitDefaultRelayURL"
    /// The relay used when Settings is blank: the one the build names, so a
    /// build signed for its own relay needs no source edit, else upstream's.
    nonisolated static let defaultRelayURL = buildDefaultRelayURL(info: Bundle.main.infoDictionary)

    /// The relay a build's Info.plist names, if it is a usable HTTPS relay
    /// URL; anything else (empty, unexpanded, cleartext) is upstream's relay.
    nonisolated static func buildDefaultRelayURL(info: [String: Any]?) -> URL {
        guard let value = (info?[defaultRelayInfoKey] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              let url = usableRelayURL(value),
              url.scheme?.lowercased() == "https" else {
            return upstreamRelayURL
        }
        return url
    }

    /// The relay a saved Settings value points at. Blank (or
    /// whitespace-only) means the default relay, and so does anything
    /// without a host, which Settings would never have saved.
    nonisolated static func configuredRelayURL(from saved: String?) -> URL {
        if let trimmed = saved?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty,
           let url = usableRelayURL(trimmed) {
            return url
        }
        return defaultRelayURL
    }

    /// Whether a Settings value can be saved: blank (the default relay) or
    /// a URL with a host that the transport policy accepts (HTTPS, or HTTP
    /// to a loopback relay). Anything else would either silently fall back
    /// to the default in `configuredRelayURL(from:)` or be refused later,
    /// after it was already saved.
    nonisolated static func isValidRelayInput(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        // Same check as `configuredRelayURL(from:)`, so a value that
        // passes here is exactly the relay that will be used.
        guard let url = usableRelayURL(trimmed) else {
            return false
        }
        return RelayTransportPolicy.allowsCredentialTransport(url)
    }

    /// The relay chosen in Settings > Notifications.
    var configuredRelayURL: URL {
        Self.configuredRelayURL(from: UserDefaults.standard.string(forKey: Self.relayURLDefaultsKey))
    }

    /// Where relay requests go: the relay that issued this phone's
    /// credential, so editing the Settings field never sends that
    /// credential to a different host. Only with no registration (nothing
    /// to leak) does the configured relay apply. An issuer that isn't a
    /// usable relay URL yields nil: its credential must not go anywhere,
    /// least of all to the configured relay.
    nonisolated static func requestRelayURL(issuer: String?, configured: URL) -> URL? {
        guard let issuer else { return configured }
        return usableRelayURL(issuer)
    }

    /// The one check for "is this a relay URL": it parses and names a
    /// host. Used for the configured relay, Settings input and stored
    /// issuers alike; anything else (e.g. "https:") is unusable.
    nonisolated static func usableRelayURL(_ value: String) -> URL? {
        guard let url = URL(string: value), let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    /// Stands in for an unusable issuer. It fails the transport policy, so
    /// every credential-bearing request is refused before it is sent.
    nonisolated static let unusableRelayURL = URL(string: "unusable-relay:refused")!

    /// Whether two relay URLs name the same relay, ignoring cosmetic
    /// differences (case of scheme and host, default port, trailing
    /// slash) so an edit like adding "/" doesn't force a move and re-pair.
    /// An unusable issuer is never "the same", so Settings offers a move,
    /// which registers afresh and recovers.
    nonisolated static func isSameRelay(_ issuer: String?, _ configured: URL) -> Bool {
        guard let issuer, let issuerURL = usableRelayURL(issuer),
              let lhs = URLComponents(url: issuerURL, resolvingAgainstBaseURL: false),
              let rhs = URLComponents(url: configured, resolvingAgainstBaseURL: false) else {
            return false
        }
        func key(_ c: URLComponents) -> String {
            let scheme = c.scheme?.lowercased() ?? ""
            let defaultPort = scheme == "https" ? 443 : scheme == "http" ? 80 : nil
            let port = c.port ?? defaultPort
            var path = c.path
            while path.hasSuffix("/") { path.removeLast() }
            return "\(scheme)://\(c.host?.lowercased() ?? ""):\(port.map(String.init) ?? "")\(path)"
        }
        return key(lhs) == key(rhs)
    }

    /// `applyRelayChange()` moves the registration when the configured
    /// relay changes.
    private var relayURL: URL {
        Self.requestRelayURL(issuer: registration?.relayURL, configured: configuredRelayURL)
            ?? Self.unusableRelayURL
    }
    /// The bundle ID the relay sends this app's pushes to: the app's own,
    /// so a build under another bundle ID registers as itself.
    private let bundleID = PushNotificationService.registrationBundleID(Bundle.main.bundleIdentifier)

    nonisolated static func registrationBundleID(_ identifier: String?) -> String {
        guard let identifier, !identifier.isEmpty else { return "com.milim.relay" }
        return identifier
    }

    private var registration: StoredRegistration? {
        didSet { relayHasLocationToken = registration?.locationToken != nil }
    }
    /// The relay has the Apple Watch's PushKit token on another iPhone's
    /// registration (the Watch moved here from it), so calls ring the Watch
    /// for that iPhone, not this one. Pairing a profile here moves it
    /// (relay 0.23, plugin 0.113).
    @Published private(set) var watchRingsForAnotherIPhone = false
    /// The relay holds this iPhone's location push token, so Hermes can ask
    /// it for a fresh position (Settings > Location says when not, #287).
    @Published private(set) var relayHasLocationToken = false
    /// Sends a registration update to the relay; tests answer it instead.
    var sendRegistrationUpdate: @MainActor (URLRequest) async throws -> (Data, URLResponse) = {
        try await URLSession.shared.data(for: $0)
    }
    /// Asks the relay for its metadata (`GET /v1/meta`); tests answer it
    /// instead.
    var sendMetaRequest: @MainActor (URLRequest) async throws -> (Data, URLResponse) = {
        try await URLSession.shared.data(for: $0)
    }
    /// Sends a new registration to the relay (`POST /v1/installations`);
    /// tests answer it instead.
    var sendRegistrationCreate: @MainActor (URLRequest) async throws -> (Data, URLResponse) = {
        try await URLSession.shared.data(for: $0)
    }
    private var deviceToken: String?
    private var tokenContinuation: CheckedContinuation<String, Error>?
    /// Registration proof: the relay pushes a one-time nonce to the device
    /// token, and the registration (or a move to a new token) sends it back.
    private var awaitingTokenChallenge = false
    private var receivedTokenChallenge: String?
    private var tokenChallengeContinuation: CheckedContinuation<String, Error>?
    /// Callers waiting for another proof to finish: each nonce works once.
    private var tokenProofWaiters: [CheckedContinuation<Void, Never>] = []
    private var navigationRetryTask: Task<Void, Never>?
    /// Retrying a failed open is bounded by time from the tap, not by a
    /// count (#789): a cold launch on a slow network can fail several reads
    /// while it connects and loads the session catalog, and the tap should
    /// still open once it has. A disconnected app makes no attempt (the
    /// route waits for `isConnected`), and the reconnect retries the target
    /// while it is still pending.
    private var pendingRetryCount = 0
    private var pendingRouteDeadline: ContinuousClock.Instant?
    /// Whether an open of the pending tap has started, and when its
    /// scheduled retry last came due: the two that decide whether a run
    /// past the window may still open it (`beginNotificationRoute`).
    private var pendingRouteOpenStarted = false
    private var pendingRouteRetryFiredAt: ContinuousClock.Instant?
    /// How late after coming due a scheduled retry may still start past the
    /// window. Its run normally follows at once; one held back longer (the
    /// app was suspended meanwhile) is a late open like any other.
    private let scheduledRetryStartAllowance: Duration = .seconds(2)
    private let retryDelay: Duration
    private let maxRetryDelay: Duration = .seconds(8)
    private let routeRetryWindow: Duration
    private let now: () -> ContinuousClock.Instant
    /// Where a tap waiting for a call is kept (`WaitingTap`); nil keeps it
    /// only in memory.
    private let keptTaps: UserDefaults?
    private let date: () -> Date
    static let waitingTapKey = "conduit.notifications.waitingTap"
    static let waitingPulseQuietKey = "conduit.notifications.waitingPulseQuiet"
    /// How long after its wait began a kept tap still opens after a
    /// relaunch: closing Conduit ends a call on the phone, and a launch
    /// much later shouldn't switch workspace for an old tap.
    static let waitingTapLifetime: TimeInterval = 2 * 3600

    var isEnabled: Bool { registration != nil && preferences.enabled }
    var statusText: String {
        if isWorking { return AppLocalization.string("Updating", table: .notifications) }
        if isEnabled { return AppLocalization.string("Enabled", table: .notifications) }
        if authorizationStatus == .denied { return AppLocalization.string("Notifications denied", table: .notifications) }
        return AppLocalization.string("Off")
    }

    init(
        retryDelay: Duration = .seconds(1),
        routeRetryWindow: Duration = .seconds(30),
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
        keptTaps: UserDefaults? = nil,
        date: @escaping () -> Date = Date.init
    ) {
        self.retryDelay = retryDelay
        self.routeRetryWindow = routeRetryWindow
        self.now = now
        self.keptTaps = keptTaps
        self.date = date
        // Read before a stored registration's preferences are assigned:
        // `preferences` is @Published, and its didSet (the App Group mirror)
        // runs for that assignment, which would write the registration's
        // sound over this iPhone's pick (#4500).
        let pickedSound = NotificationSound.picked
        if let data = KeychainHelper.loadPushRegistration(),
           var saved = try? JSONDecoder().decode(StoredRegistration.self, from: data) {
            // Registrations saved before the relay was recorded don't say
            // which relay issued them, and that can't be recovered. The
            // configured relay is where their requests have been going, so
            // it's the best guess; forcing a move instead would make every
            // existing user re-pair. If an older build changed the relay
            // after registering, the installation on the original relay
            // stays orphaned, as it already was.
            let needsRelayStamp = saved.relayURL == nil
            if needsRelayStamp {
                saved.relayURL = configuredRelayURL.absoluteString
            }
            registration = saved
            // `registration`'s didSet doesn't run in init (a plain stored
            // property; `preferences`, @Published, does mirror, see above).
            relayHasLocationToken = saved.locationToken != nil
            preferences = saved.preferences
            if needsRelayStamp { persistRegistration() }
        }
        // A stored registration keeps its level: Chat names is only a new
        // one's (issue 3592), so a Generic picked before it stays Generic.
        // #3558's marker of a pick is read by nothing now.
        UserDefaults.standard.removeObject(forKey: "conduit.notifications.detailChosen")
        // The sound is this iPhone's own pick, kept in the App Group: a
        // pick the relay never took (offline, an older relay, no
        // registration) survives a relaunch and goes with the next update.
        preferences.sound = pickedSound
        NotificationSharedSettings.mirror(preferences)
        NotificationSharedSettings.appLanguage = AppLanguage.current.rawValue
        refreshEncryptionState()
        restoreWaitingTap()
        restoreWaitingPulseQuiet()
    }

    // MARK: End-to-end encryption (#431)

    /// Where pairing keys live: the Keychain, shared with the Notification
    /// Service Extension. The unsigned simulator host has no keychain access
    /// group, so tests pass records to the parameterized functions instead.
    static var e2eKeyStore: E2EKeyStoring = KeychainE2EKeyStore()
    /// Messages already routed from a tap, shared with the extension's
    /// delivery records.
    static let e2eSeenStore: E2ESeenStore = .shared

    static let e2ePath = "/api/plugins/conduit_push/e2e"
    /// Settings > Notifications disables Rotate while a run is under way.
    @Published private(set) var isProvisioningEncryption = false
    /// The last provisioning run to start: its dashboard, and the profiles
    /// it settled. One whose host didn't answer isn't among them, so a call
    /// that waited for that profile still runs.
    private var encryptionRun: (number: Int, dashboardID: UUID, settled: Set<String>)?
    /// Calls waiting for the run under way to end.
    private(set) var encryptionRunWaiters: [CheckedContinuation<Void, Never>] = []

    func refreshEncryptionState() {
        // Unreadable (a launch before first unlock): keep what was shown.
        guard let records = Self.e2eKeyStore.readRecords() else { return }
        encryptedGatewayIDs = Set(records.filter { $0.retiredAt == nil }.map(\.gatewayID))
        encryptionRecords = records
    }

    /// The stored keys as last read, for the padlock; nil until they could
    /// be read (before first unlock).
    @Published private(set) var encryptionRecords: [E2EKeyRecord]?

    /// What a host confirmed about its pairing's key.
    struct EncryptionConfirmation: Codable, Equatable {
        /// The key the host seals with.
        let kid: String
        /// The host's plugin keeps a replaced key, so this iPhone rotates.
        let rotates: Bool
    }

    /// Whether a pairing's notifications are private, for the padlock.
    enum EncryptionAssurance: Equatable {
        /// The host seals with a key only this iPhone holds, and it's fresh.
        case ensured(keyCreatedAt: Date, rotates: Bool, quantumSafe: Bool)
        /// This iPhone holds a key the host hasn't confirmed yet (it does
        /// on the next connect to its dashboard).
        case unconfirmed
        /// The host seals with a key this iPhone doesn't hold (lost, or a
        /// change that never finished): pushes show generic text until the
        /// next connect sets up a new one.
        case mismatched
        /// The key is past its rotation date and the grace period, so a
        /// rotation keeps failing.
        case overdue(keyCreatedAt: Date)
        case notEncrypted
    }

    nonisolated static func encryptionAssurance(
        gatewayID: String,
        installationID: String?,
        records: [E2EKeyRecord],
        confirmation: EncryptionConfirmation?,
        now: Date = Date()
    ) -> EncryptionAssurance {
        let current = NotificationE2E.currentRecord(gatewayID: gatewayID, installationID: installationID, records: records)
        guard let confirmation else { return current == nil ? .notEncrypted : .unconfirmed }
        guard let held = records.first(where: {
            $0.kid == confirmation.kid && $0.gatewayID == gatewayID && $0.installationID == installationID
        }) else {
            return .mismatched
        }
        if confirmation.rotates,
           now.timeIntervalSince(held.createdAt) >= NotificationE2E.keyMaxAge + NotificationE2E.previousKeyGrace {
            return .overdue(keyCreatedAt: held.createdAt)
        }
        return .ensured(keyCreatedAt: held.createdAt, rotates: confirmation.rotates,
                        quantumSafe: held.suite == NotificationKeyRotation.suitePQ)
    }

    func encryptionAssurance(gatewayID: String) -> EncryptionAssurance {
        // Keys that can't be read can't open anything: the row explains
        // that instead of waiting on a host check.
        guard let records = encryptionRecords else { return .notEncrypted }
        // The host moved to a key this iPhone couldn't save.
        if unsavedRotationGatewayIDs.contains(gatewayID) { return .mismatched }
        return Self.encryptionAssurance(
            gatewayID: gatewayID,
            installationID: registration?.installationID,
            records: records,
            confirmation: encryptionConfirmations[gatewayID]
        )
    }

    /// Whether any of these pairings can rotate its key now.
    func canRotateEncryptionKeys(gatewayIDs: [String]) -> Bool {
        gatewayIDs.contains { encryptionConfirmations[$0]?.rotates == true }
    }

    /// Settings > Notifications > Rotate: new keys on the next provisioning
    /// run, which the caller starts.
    func requestEncryptionKeyRotation() {
        rotationRequested = true
    }

    private static let encryptionConfirmationsKey = "conduit.e2e.confirmations"

    nonisolated private static func loadEncryptionConfirmations() -> [String: EncryptionConfirmation] {
        guard let data = UserDefaults.standard.data(forKey: encryptionConfirmationsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: EncryptionConfirmation].self, from: data)) ?? [:]
    }

    private func setEncryptionConfirmation(_ confirmation: EncryptionConfirmation?, gatewayID: String) {
        encryptionConfirmations[gatewayID] = confirmation
        if let data = try? JSONEncoder().encode(encryptionConfirmations) {
            UserDefaults.standard.set(data, forKey: Self.encryptionConfirmationsKey)
        }
    }

    /// The host's key for a pairing is the one this iPhone treats as
    /// current: a key the host took after a rotation whose answer never
    /// arrived comes back, and the others for the pairing are retired.
    private func adoptConfirmedKey(kid: String, installationID: String, gatewayID: String, records: inout [E2EKeyRecord], now: Date) {
        for (index, record) in records.enumerated()
        where record.installationID == installationID && record.gatewayID == gatewayID {
            let retiredAt: Date? = record.kid == kid ? nil : (record.retiredAt ?? now)
            guard retiredAt != record.retiredAt, Self.e2eKeyStore.save(record.retired(at: retiredAt)) else { continue }
            records[index] = record.retired(at: retiredAt)
        }
    }

    /// Gives every pairing of this dashboard's profiles that belongs to this
    /// iPhone an end-to-end encryption key, over the dashboard connection so
    /// the secret never passes through the relay. A pairing whose key the
    /// plugin already holds is left alone; one the plugin holds a key for
    /// that this iPhone lacks (a reinstall, or a save that never finished)
    /// gets a new one. The key only counts as established, and the
    /// downgrade rule only applies, after the plugin confirms it.
    ///
    /// A call made while another run is under way waits and then runs too:
    /// that run may already be past the profile this one is for. A pairing
    /// made meanwhile used to be left with no key until the next connect,
    /// and its calls rang the Watch but ended at once on this iPhone, which
    /// can't trust what it can't open (issue 5499).
    func provisionEncryption(
        dashboardID: UUID,
        profiles: [String],
        request: (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]
    ) async {
        // One run at a time: two overlapping runs would each post a key for
        // the same pairing, and the plugin and this iPhone could keep
        // different ones.
        let lastStarted = encryptionRun?.number ?? 0
        while isProvisioningEncryption {
            await withCheckedContinuation { encryptionRunWaiters.append($0) }
        }
        // Another call that waited settled the same profiles meanwhile.
        if let run = encryptionRun, run.number > lastStarted, run.dashboardID == dashboardID,
           run.settled.isSuperset(of: profiles) { return }
        guard let installationID = registration?.installationID else { return }
        isProvisioningEncryption = true
        encryptionRun = ((encryptionRun?.number ?? 0) + 1, dashboardID, [])
        defer {
            isProvisioningEncryption = false
            let waiting = encryptionRunWaiters
            encryptionRunWaiters = []
            for waiter in waiting { waiter.resume() }
        }
        // Keys that can't be read right now: new ones would replace them on
        // the plugin and leave them orphaned here. Provisioning runs again on
        // the next connect.
        Self.e2eKeyStore.removeUnparseable()
        guard var records = Self.e2eKeyStore.readRecords() else { return }
        // Keys a rotation replaced over a week ago: the host dropped them too.
        let now = Date()
        let expiredKIDs = Set(NotificationE2E.expiredRecords(records, now: now).map(\.kid))
        for kid in expiredKIDs { Self.e2eKeyStore.remove(kid: kid) }
        records.removeAll { expiredKIDs.contains($0.kid) }
        // A marker with no keys means they are gone for good (a restore to
        // another iPhone drops this-device-only Keychain items but brings the
        // App Group marker back). Start over as on the first key; the marker
        // stays, so plaintext stays untrusted until then.
        let markerWasSet = NotificationSharedSettings.keysProvisioned
        // Keys without the marker (a lost file, or a reinstall that kept the
        // Keychain): put it back so unreadable keys still fail closed.
        if !records.isEmpty { guard NotificationSharedSettings.markKeysProvisioned() else { return } }
        if records.isEmpty && relayMeta == nil {
            // The keyless pairings plaintext stays trusted for are fixed when
            // the first key is stored: make sure they are known by then.
            await refreshMeta()
            // Without the relay's list the frozen set would be empty and
            // every keyless pairing would lose routing for good. Provisioning
            // runs again on the next connect.
            guard relayMeta != nil else { return }
        }
        // A tap on Rotate is used up only once a pairing got a new key; a run
        // that rotates nothing (no host reached, or none that can rotate)
        // keeps it for the next one.
        let forceRotation = rotationRequested
        rotationRequested = false
        var rotatedAny = false
        // Pairings that got a new key in this run, so a lost reply's resend
        // and a Rotate tap don't rotate the same pairing twice.
        var rotatedGateways: Set<String> = []
        defer {
            rotationRequested = Self.rotationStillRequested(
                atStart: forceRotation, tappedSince: rotationRequested, rotatedAny: rotatedAny
            )
        }
        for profile in profiles {
            let path = DashboardPath.withProfile(Self.e2ePath, profile: profile)
            // This device's own pairing, among the profile's devices (issue 2758).
            guard let status = try? await request(Self.e2eStatusPath(profile: profile, installationID: installationID), "GET", nil)
            else { continue }
            // Unregistered or moved relays while the request was out: what
            // the host says is about a pairing this iPhone no longer has, so
            // no key is adopted, retired or rotated for it.
            guard registration?.installationID == installationID else { break }
            let rotates = Self.hostKeepsReplacedKeys(status: status)
            // Inline rotation (notifier 0.72+): the best suite both sides run.
            let inlineSuite = NotificationKeyRotation.suite(hostSuites: status["rotate_suites"] as? [String] ?? [])
            if let statusGateway = status["gateway_id"] as? String, let pending = pendingRotations[statusGateway],
               (status["e2e"] as? [String: Any])?["kid"] as? String == pending.kidNew {
                // The host took a rotation whose reply was lost, or whose key
                // couldn't be saved: ask again.
                let outcome = await finishInlineRotation(pending, dashboardID: dashboardID, profile: profile,
                                                         records: &records, request: request)
                if outcome == .rotated {
                    rotatedAny = true
                    rotatedGateways.insert(statusGateway)
                }
                // Still not saved: it stays pending for the next connect
                // rather than handing a key over through the dashboard now.
                // Otherwise the dashboard handover below stays the fallback.
                if outcome.waitsForNextConnect { continue }
            }
            guard let gatewayID = Self.gatewayNeedingEncryptionKey(status: status, installationID: installationID, records: records) else {
                if let held = Self.confirmedKey(status: status, installationID: installationID, records: records) {
                    adoptConfirmedKey(kid: held.kid, installationID: installationID, gatewayID: held.gatewayID, records: &records, now: now)
                    setEncryptionConfirmation(EncryptionConfirmation(kid: held.kid, rotates: rotates), gatewayID: held.gatewayID)
                    // The host seals with a key this iPhone holds: no new key
                    // is waiting to be saved.
                    unsavedRotationGatewayIDs.remove(held.gatewayID)
                    let hostAsks = status["rotate"] as? Bool == true || forceRotation
                    let rotatedThisRun = rotatedGateways.contains(held.gatewayID)
                    if let inlineSuite,
                       Self.wantsInlineRotation(held: held, suite: inlineSuite, hostAsks: hostAsks, rotatedThisRun: rotatedThisRun) {
                        let outcome = await rotateInline(held, suite: inlineSuite, dashboardID: dashboardID, profile: profile,
                                                         records: &records, request: request)
                        if outcome == .rotated {
                            rotatedAny = true
                            rotatedGateways.insert(held.gatewayID)
                        }
                        // The host may seal with a key not held here.
                        if outcome.keepsPending { continue }
                    } else if rotates && hostAsks && !rotatedThisRun {
                        guard await rotateEncryptionKey(of: held, dashboardID: dashboardID, profile: profile, path: path,
                                                        records: &records, request: request) else { continue }
                        rotatedAny = true
                        rotatedGateways.insert(held.gatewayID)
                    }
                }
                encryptionRun?.settled.insert(profile)
                continue
            }
            let record = NotificationE2E.newRecord(
                installationID: installationID,
                gatewayID: gatewayID,
                dashboardID: dashboardID.uuidString,
                profile: profile
            )
            let body: [String: Any] = [
                "installation_id": installationID,
                "gateway_id": gatewayID,
                "kid": record.kid,
                "secret": NotificationE2E.base64URL(record.secret),
            ]
            guard let response = try? await request(path, "POST", body),
                  response["ok"] as? Bool == true,
                  response["kid"] as? String == record.kid else {
                continue
            }
            // Unregistered or moved relays while the request was out: the
            // key belongs to a pairing this iPhone no longer has.
            guard registration?.installationID == installationID else { break }
            // The first key freezes the keyless pairings plaintext may still
            // come from, and the marker goes down before the key so no
            // stored key ever exists without it.
            let firstKey = records.isEmpty
            if firstKey {
                guard let relayMeta else { break }
                // Starting over after lost keys, the set still only shrinks.
                NotificationSharedSettings.knownGatewayIDs = NotificationE2E.knownGatewayIDs(
                    listed: Set(relayMeta.gateways.map(\.id)),
                    previous: NotificationSharedSettings.knownGatewayIDs,
                    holdsKeys: markerWasSet
                )
            }
            guard NotificationSharedSettings.markKeysProvisioned() else { break }
            guard Self.e2eKeyStore.save(record) else {
                if firstKey && !markerWasSet { NotificationSharedSettings.clearKeysProvisioned() }
                continue
            }
            // The plugin now seals with this key. An older plugin dropped the
            // one it replaced; a newer one keeps it for a week, and so do we.
            for stale in records
            where stale.installationID == installationID && stale.gatewayID == gatewayID && stale.kid != record.kid {
                if rotates, stale.retiredAt == nil, Self.e2eKeyStore.save(stale.retired(at: now)) { continue }
                if !rotates { Self.e2eKeyStore.remove(kid: stale.kid) }
            }
            records = records.compactMap { stale in
                guard stale.installationID == installationID && stale.gatewayID == gatewayID else { return stale }
                return rotates ? (stale.retiredAt == nil ? stale.retired(at: now) : stale) : nil
            }
            records.append(record)
            rotatedAny = true
            rotatedGateways.insert(gatewayID)
            setEncryptionConfirmation(EncryptionConfirmation(kid: record.kid, rotates: rotates), gatewayID: gatewayID)
            // An inline rotation the handed-over key replaces can't be
            // answered any more.
            pendingRotations[gatewayID] = nil
            unsavedRotationGatewayIDs.remove(gatewayID)
            // That key crossed the dashboard connection: replace it at once
            // with one from a key exchange, so only this handover depends on
            // the connection.
            if let inlineSuite,
               await rotateInline(record, suite: inlineSuite, dashboardID: dashboardID, profile: profile,
                                  records: &records, request: request).keepsPending { continue }
            encryptionRun?.settled.insert(profile)
        }
        refreshEncryptionState()
    }

    /// Whether a pairing's key should rotate inline now: the host asks (age
    /// or a request), the key was handed over through the dashboard (so only
    /// that connection protected it), or this iPhone can now run a better
    /// suite than the one that made it (an update to iOS 26).
    /// A pairing that already got a new key in this run waits for the next.
    nonisolated static func wantsInlineRotation(held: E2EKeyRecord, suite: String, hostAsks: Bool, rotatedThisRun: Bool = false) -> Bool {
        if rotatedThisRun { return false }
        if hostAsks || held.suite == nil { return true }
        return suite == NotificationKeyRotation.suitePQ && held.suite != NotificationKeyRotation.suitePQ
    }

    /// Whether a Rotate tap is still owed after a provisioning run: one the
    /// run started with, or one made while it ran, is used up once the run
    /// gave a pairing a new key (a tap during a rotation joins it); a run
    /// that rotated nothing keeps it for the next.
    nonisolated static func rotationStillRequested(atStart: Bool, tappedSince: Bool, rotatedAny: Bool) -> Bool {
        !rotatedAny && (atStart || tappedSince)
    }

    /// How an inline rotation's request ended.
    enum InlineRotationOutcome: Equatable {
        /// The host wasn't reached: it may have rotated, so the request is
        /// kept for a resend.
        case unreachable
        /// Refused, unverifiable or for a pairing this iPhone no longer
        /// has: the current key stays and the request is dropped.
        case refused
        /// Verified, but the new key couldn't be saved: the request is kept
        /// so the next connect asks again and derives the same key.
        case unsaved
        case rotated

        /// Whether the pending request is kept for a resend.
        var keepsPending: Bool { self == .unreachable || self == .unsaved }

        /// Whether a resend that ended this way leaves the pairing alone
        /// until the next connect: a verified key the Keychain refused is
        /// asked for again then, not replaced by a dashboard handover in the
        /// same run. An unreachable or refusing host still gets the handover.
        var waitsForNextConnect: Bool { self == .unsaved }
    }

    /// Rotates a pairing's key through a key exchange sealed with the
    /// current key, so the new secret never crosses the dashboard connection.
    @discardableResult
    private func rotateInline(
        _ current: E2EKeyRecord,
        suite: String,
        dashboardID: UUID,
        profile: String,
        records: inout [E2EKeyRecord],
        request: (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]
    ) async -> InlineRotationOutcome {
        guard let pending = try? NotificationKeyRotation.start(current: current, suite: suite) else { return .refused }
        pendingRotations[current.gatewayID] = pending
        let outcome = await finishInlineRotation(pending, dashboardID: dashboardID, profile: profile, records: &records, request: request)
        // A lost reply can mean the host already seals with a key this
        // iPhone lacks, and its calls don't ring here until it has it: asked
        // once more now, which the host answers with the same reply, rather
        // than only on the next connect (issue 5499).
        guard outcome == .unreachable else { return outcome }
        return await finishInlineRotation(pending, dashboardID: dashboardID, profile: profile, records: &records, request: request)
    }

    private func finishInlineRotation(
        _ pending: NotificationKeyRotation.Pending,
        dashboardID: UUID,
        profile: String,
        records: inout [E2EKeyRecord],
        request: (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]
    ) async -> InlineRotationOutcome {
        let gatewayID = pending.current.gatewayID
        let outcome = await sendInlineRotation(pending, dashboardID: dashboardID, profile: profile,
                                               records: &records, request: request)
        if !outcome.keepsPending { pendingRotations[gatewayID] = nil }
        switch outcome {
        case .unsaved: unsavedRotationGatewayIDs.insert(gatewayID)
        case .refused, .rotated: unsavedRotationGatewayIDs.remove(gatewayID)
        case .unreachable: break
        }
        return outcome
    }

    private func sendInlineRotation(
        _ pending: NotificationKeyRotation.Pending,
        dashboardID: UUID,
        profile: String,
        records: inout [E2EKeyRecord],
        request: (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]
    ) async -> InlineRotationOutcome {
        let path = DashboardPath.withProfile(NotificationKeyRotation.path, profile: profile)
        let response: [String: Any]
        do {
            response = try await request(path, "POST", pending.request)
        } catch {
            // The host may have rotated already: asked again later.
            return .unreachable
        }
        let now = Date()
        // Unregistered or moved relays while the request was out: the key
        // would belong to a pairing this iPhone no longer has.
        guard registration?.installationID == pending.current.installationID,
              response["ok"] as? Bool == true,
              let reply = response["rotation"] as? [String: Any],
              let record = try? NotificationKeyRotation.finish(pending, reply: reply, dashboardID: dashboardID.uuidString,
                                                                profile: profile, now: now) else {
            // Refused or unverifiable: the current key stays, and asking
            // again would get the same answer. A host that did rotate reports
            // a key this iPhone lacks, and the next connect hands over a
            // fresh one.
            return .refused
        }
        guard Self.e2eKeyStore.save(record) else {
            // The host seals with the new key now, so its pushes show generic
            // text until this iPhone holds it. The next connect asks again
            // (the host answers the same request the same way) instead of
            // handing a key over through the dashboard.
            return .unsaved
        }
        records.append(record)
        adoptConfirmedKey(kid: record.kid, installationID: record.installationID, gatewayID: record.gatewayID, records: &records, now: now)
        setEncryptionConfirmation(EncryptionConfirmation(kid: record.kid, rotates: true), gatewayID: record.gatewayID)
        return .rotated
    }

    /// Whether the host keeps a replaced key for answers in flight, so new
    /// keys lose nothing (notifier 0.71+, which reports `rotate`).
    nonisolated static func hostKeepsReplacedKeys(status: [String: Any]) -> Bool {
        (status["rotate"] as? Bool) != nil
    }

    /// The key this iPhone holds that the host says it seals with, or nil.
    nonisolated static func confirmedKey(status: [String: Any], installationID: String, records: [E2EKeyRecord]) -> E2EKeyRecord? {
        guard status["ok"] as? Bool == true,
              status["paired"] as? Bool == true,
              status["crypto"] as? Bool != false,
              status["installation_id"] as? String == installationID,
              let gatewayID = status["gateway_id"] as? String,
              let kid = (status["e2e"] as? [String: Any])?["kid"] as? String else {
            return nil
        }
        return records.first { $0.kid == kid && $0.gatewayID == gatewayID && $0.installationID == installationID }
    }

    /// Hands the host a new key for a pairing that already has one. The new
    /// key is saved before it is sent, so a push sealed with it always opens;
    /// the old one stays a week for pushes and answers already on their way.
    /// True once the host took it.
    private func rotateEncryptionKey(
        of current: E2EKeyRecord,
        dashboardID: UUID,
        profile: String,
        path: String,
        records: inout [E2EKeyRecord],
        request: (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]
    ) async -> Bool {
        let now = Date()
        // Retired until the host takes it: answers stay sealed with the key
        // the host is known to hold.
        let record = NotificationE2E.newRecord(
            installationID: current.installationID,
            gatewayID: current.gatewayID,
            dashboardID: dashboardID.uuidString,
            profile: profile,
            now: now
        ).retired(at: now)
        guard Self.e2eKeyStore.save(record) else { return false }
        records.append(record)
        let body: [String: Any] = [
            "installation_id": record.installationID,
            "gateway_id": record.gatewayID,
            "kid": record.kid,
            "secret": NotificationE2E.base64URL(record.secret),
        ]
        let response: [String: Any]
        do {
            response = try await request(path, "POST", body)
        } catch {
            // The host may have taken it with the answer lost: the key stays
            // (retired) so its pushes open, and the next connect adopts it if
            // the host reports it.
            return false
        }
        // Unregistered or moved relays while the request was out (as for a
        // first key): the key belongs to a pairing this iPhone no longer has.
        guard response["ok"] as? Bool == true, response["kid"] as? String == record.kid,
              registration?.installationID == record.installationID else {
            Self.e2eKeyStore.remove(kid: record.kid)
            records.removeAll { $0.kid == record.kid }
            return false
        }
        adoptConfirmedKey(kid: record.kid, installationID: record.installationID, gatewayID: record.gatewayID, records: &records, now: now)
        setEncryptionConfirmation(EncryptionConfirmation(kid: record.kid, rotates: true), gatewayID: record.gatewayID)
        return true
    }

    /// The relay gateway id of a profile's pairing that still needs a key
    /// from this iPhone, or nil: not paired, paired with another device, an
    /// old pairing without a gateway id, a host that can't encrypt, or a key
    /// this iPhone already holds.
    nonisolated static func gatewayNeedingEncryptionKey(status: [String: Any], installationID: String, records: [E2EKeyRecord]) -> String? {
        guard status["ok"] as? Bool == true,
              status["paired"] as? Bool == true,
              status["crypto"] as? Bool != false,
              status["installation_id"] as? String == installationID,
              let gatewayID = status["gateway_id"] as? String, !gatewayID.isEmpty else {
            return nil
        }
        if let kid = (status["e2e"] as? [String: Any])?["kid"] as? String,
           records.contains(where: { $0.kid == kid && $0.gatewayID == gatewayID && $0.installationID == installationID }) {
            return nil
        }
        return gatewayID
    }

    /// Forgets the keys of an installation this iPhone no longer uses.
    func removeEncryptionKeys(installationID: String) {
        // Unreadable now: the keys stay inert (no envelope matches them) and
        // go on the next removal.
        if let stored = Self.e2eKeyStore.readRecords() {
            // A guest's key goes too; a push sealed for it, tapped later, still opens the guest home.
            let guestKids = Set(GuestAccessStore(appliesPending: false).all.compactMap(\.pushKid))
            for record in stored where record.installationID == installationID {
                if guestKids.contains(record.kid) { GuestNotifications.retire(kid: record.kid) }
                Self.e2eKeyStore.remove(kid: record.kid)
            }
        }
        // With no key left, the next first key freezes a fresh set. Only on
        // a real read: an unreadable store may still hold other keys.
        if Self.e2eKeyStore.readRecords()?.isEmpty == true {
            NotificationSharedSettings.knownGatewayIDs = []
            NotificationSharedSettings.clearKeysProvisioned()
            encryptionConfirmations = [:]
            UserDefaults.standard.removeObject(forKey: Self.encryptionConfirmationsKey)
        }
        UserDefaults.standard.removeObject(forKey: Self.encryptedDecisionGatewaysKey)
        // The row cards' seal contexts stay: a refusal is worked out from
        // the keys left at the send, so a context only ever refuses.
        refreshEncryptionState()
    }

    /// A clarify answer for a gateway with an encryption key is sealed for
    /// it; the plugin rejects plaintext from an encrypted pairing.
    /// Whether a row-drawn card's unsealed answer is refused, worked out
    /// at the send from the keys as they are then: a key gone since the
    /// card was drawn counts, and keys that can't be read refuse too.
    /// A card with no context (a push's, or a plaintext pairing's) sends.
    nonisolated static func rowCardAnswerRefused(
        context: RowCardSealContext?,
        body: [String: String],
        installationID: String?,
        records: [E2EKeyRecord]?
    ) -> Bool {
        guard let context, body["answer"] != nil else { return false }
        guard let records else { return true }
        let gatewayID = body["gateway_id"] ?? context.gatewayID
        // An encrypted pairing's answer never goes unsealed: one whose key
        // came after the card was drawn (no route kept for it) is refused too.
        if NotificationE2E.currentRecord(gatewayID: gatewayID, installationID: installationID, records: records) != nil {
            return true
        }
        return AppState.needsYouCardMustSeal(
            gatewayID: gatewayID,
            dashboardID: context.dashboardID,
            profile: context.profile,
            installationID: installationID,
            records: records
        )
    }

    nonisolated static func sealedRespondBody(
        _ body: [String: String],
        requestID: String,
        installationID: String?,
        records: [E2EKeyRecord]
    ) throws -> [String: String] {
        guard let gatewayID = body["gateway_id"],
              let answer = body["answer"],
              let record = NotificationE2E.currentRecord(gatewayID: gatewayID, installationID: installationID, records: records) else {
            return body
        }
        var sealed = body
        sealed["answer"] = try NotificationE2E.sealAnswer(answer, record: record, requestID: requestID, questionID: body["question_id"])
        return sealed
    }

    func refresh() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }

    /// Loads relay + plugin compatibility state for Settings > Notifications.
    /// Nil after a completed fetch (also on 404 from older/self-hosted relays)
    /// renders as unknown; `isFetchingMeta` distinguishes that from an
    /// in-flight request so the UI never diagnoses "predates version
    /// reporting" while still loading.
    func refreshMeta() async {
        guard let registration else {
            relayMeta = nil
            relayMetaFetchFailed = false
            relayLacksMetaRoute = false
            relayForgotRegistration = false
            isFetchingMeta = false
            return
        }
        isFetchingMeta = true
        defer { isFetchingMeta = false }
        let request: URLRequest
        do {
            // An insecure custom relay URL degrades to the unknown-meta state
            // instead of shipping the credential over cleartext.
            request = authorizedRequest(
                url: try authenticatedRelayURL("/v1/meta"),
                credential: registration.credential
            )
        } catch {
            relayMeta = nil
            // Never asked, so not an older relay: Settings says it can't reach it.
            relayMetaFetchFailed = true
            return
        }
        var status: Int?
        var fetched: RelayMetaInfo?
        var forgotten = false
        if let (data, response) = try? await sendMetaRequest(request) {
            status = (response as? HTTPURLResponse)?.statusCode
            if status == 200 { fetched = try? JSONDecoder().decode(RelayMetaInfo.self, from: data) }
            forgotten = Self.relayForgotCredential(status: status, data: data)
        }
        relayMeta = Self.relayMetaAfterFetch(previous: relayMeta, status: status, fetched: fetched)
        // The relay answered, so it isn't out of reach: it refused this
        // installation, which Settings names on its own.
        // Only about the installation it asked with: one replaced meanwhile
        // isn't the one refused.
        let forgottenNow = forgotten && self.registration?.installationID == registration.installationID
        relayForgotRegistration = forgottenNow
        relayMetaFetchFailed = !forgotten && status != 404 && (status != 200 || fetched == nil)
        relayLacksMetaRoute = status == 404
        if forgottenNow {
            Task { await registerAgainAfterRelayForgot() }
        }
        // The relay answers again: an update that failed while it couldn't
        // (a cleared location token) goes now. Nothing changed, nothing sent.
        if status == 200, fetched != nil { _ = queueRegistrationUpdate() }
    }

    /// Whether the relay itself refused the credential: a 401 with its own
    /// `{"error": "unauthorized"}` body (relay/src/server.mjs), which means
    /// the installation is gone there (Apple said its push token was gone,
    /// another registration with the same token replaced it, or a full
    /// relay reclaimed its slot). A 401 without that body came from
    /// something in front of the relay and says nothing about it.
    nonisolated static func relayForgotCredential(status: Int?, data: Data) -> Bool {
        guard status == 401 else { return false }
        return (try? JSONDecoder().decode(RelayErrorBody.self, from: data))?.error == "unauthorized"
    }

    /// What Settings > Notifications says while the relay doesn't know this
    /// iPhone, the same sentence as its refusal of a registration update.
    nonisolated static var relayForgotRegistrationNotice: String {
        relayErrorMessage(data: Data(#"{"error":"unauthorized"}"#.utf8))
    }

    /// The relay no longer knows this iPhone: registers it again, as turning
    /// notifications off and on would, so pushes don't stop for good with
    /// Settings as the only way back. Once a launch. The old installation's
    /// keys and gateway ids go with it; each profile pairs with the new one
    /// through `onRegisteredAgain`. A failure keeps the old registration, so
    /// the next launch tries again, and Settings says what happened.
    func registerAgainAfterRelayForgot() async {
        guard preferences.enabled, let previous = registration, !registeredAgainThisLaunch,
              !isWorking, !isPairing else { return }
        registeredAgainThisLaunch = true
        isWorking = true
        defer { isWorking = false }
        do {
            let token = try await requestDeviceToken()
            // Cleared so `register` creates an installation rather than
            // updating the one the relay forgot.
            registration = nil
            try await register(deviceToken: token)
        } catch {
            if registration == nil { registration = previous }
            lastError = UserFacingError.message(for: error)
            pushTokenLogger.error("Registering again after the relay forgot this iPhone failed: \(LogRedaction.message(error), privacy: .public)")
            return
        }
        removeEncryptionKeys(installationID: previous.installationID)
        forgottenInstallationID = previous.installationID
        relayGatewayIDsByRequestID.removeAll()
        relayGatewayIDOrder.removeAll()
        pairingCode = nil
        pairingExpiry = nil
        relayForgotRegistration = false
        clearTokenUpdateError()
        pushTokenLogger.notice("Registered again: the relay no longer knew this iPhone")
        await refreshMeta()
        await onRegisteredAgain?()
    }

    /// The relay's metadata after a fetch: what it said; nil from a relay
    /// without the route (404, it predates version reporting); and after a
    /// failure (offline, a relay error, an unreadable answer) the last one
    /// it said. A passing outage mustn't read as an older relay: without
    /// `location-push` the next registration update would clear the
    /// location-push token, and locates and Maps wakes would stop.
    nonisolated static func relayMetaAfterFetch(previous: RelayMetaInfo?, status: Int?, fetched: RelayMetaInfo?) -> RelayMetaInfo? {
        if status == 200, let fetched { return fetched }
        return status == 404 ? nil : previous
    }

    /// Outcome of answering ONE question of a batch relay decision
    /// (`question_id` scoped). The relay applies first-answer-wins per
    /// question: only the targeted qid locks; other qids stay open.
    enum RelayQuestionOutcome: Equatable {
        /// The qid locked. `remaining` mirrors the relay's open-qid list when
        /// reported; nil means the relay did not say.
        case locked(remaining: [String]?)
        /// Another device locked this qid first. Only this question settles
        /// as answered elsewhere; siblings stay open.
        case questionAlreadyLocked
        /// The relay RELEASED the whole decision (the native gateway path
        /// resolved the clarify): the entire pushed card must be retired.
        case decisionReleased
        /// The decision is gone (timed out or completed elsewhere).
        case noLongerActive
    }

    /// Outcome of answering a whole plugin-minted clarify
    /// (`conduit-push-…`) through the relay's decision loop (legacy
    /// single-question shape).
    enum RelayDecisionOutcome {
        case answered
        /// The decision expired (clarify timed out server-side) or is gone.
        case noLongerActive
        /// The relay released the decision: Hermes' own card was answered
        /// (the native gateway path resolved the clarify).
        case released
        /// Another device already answered this decision.
        case alreadyAnsweredElsewhere
    }

    enum RelayDecisionError: LocalizedError {
        case unregistered
        case transport(String)
        case server(Int)
        case insecureTransport
        /// Longer than the relay takes (413 `answer_too_large`).
        case answerTooLarge
        /// The profile's list names a pairing this iPhone holds no key for,
        /// while it holds one for the profile under another: the answer
        /// would go unsealed, and the plugin refuses that (issue 2692).
        case needsReconnect

        var errorDescription: String? {
            switch self {
            case .unregistered:
                return AppLocalization.string("This iPhone isn't set up to answer from notifications. Set it up again in Settings > Notifications.", table: .notifications)
            case .transport(let message):
                return AppLocalization.string("Couldn't send your answer: \(message)", table: .notifications)
            case .server:
                return AppLocalization.string("Your answer wasn't accepted. Open the chat in Conduit and answer there.", table: .notifications)
            case .insecureTransport:
                return AppLocalization.string("The notification relay address must start with https://. Fix it in Settings > Notifications.", table: .notifications)
            case .answerTooLarge:
                return AppLocalization.string("That answer is too long to send from a notification card. Open the chat in Conduit and answer there.", table: .notifications)
            case .needsReconnect:
                return AppLocalization.string("This answer can't be sent privately yet. Reconnect to this Hermes in Conduit, then answer again.", table: .notifications)
            }
        }
    }

    /// Composes a credential-bearing relay endpoint and enforces the
    /// transport policy before any `Authorization: Bearer` header is attached.
    func authenticatedRelayURL(_ path: String) throws -> URL {
        let url = relayURL.appending(path: path)
        guard RelayTransportPolicy.allowsCredentialTransport(url) else {
            throw RelayDecisionError.insecureTransport
        }
        return url
    }

    private func authorizedRequest(url: URL, credential: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Raw relay decision respond result. 404, 409, and 410 are distinct
    /// server states and must not be collapsed: 404 = unknown decision,
    /// 409 = already locked (whole decision for the legacy shape, that
    /// question only for the batch shape), 410 = the decision was RELEASED
    /// because the native gateway path resolved the clarify.
    private enum RelayRespondOutcome {
        case accepted(remaining: [String]?)
        case noLongerActive
        case alreadyLocked
        case released
    }

    // MARK: - Live Activities (#605)

    /// The installation whose relay answered 404 for the Live Activity
    /// route; pairing with another relay tries again.
    private var liveActivitiesUnsupportedInstallation: String?

    /// What a Live Activity token registration's HTTP status says about the
    /// relay's route: a success confirms it, a 404 means the relay has
    /// none, anything else says nothing.
    nonisolated static func liveActivityRouteExists(registrationStatus status: Int) -> Bool? {
        switch status {
        case 200..<300: true
        case 404: false
        default: nil
        }
    }

    /// Registers the push token of the Live Activity Conduit started for a
    /// chat, under the ids the chat is known by (at most 6, the relay's
    /// limit), so the host's progress reports reach it. Best effort: without
    /// notifications, or on a relay without the route, the activity is only
    /// updated while Conduit runs. Returns the installation whose relay
    /// took the token, the one case the Conduit plugin can update and end
    /// it by push; nil otherwise. `startedAgo` is how long ago the activity
    /// started, so the relay can end it at once when its turn ended before
    /// this registration came.
    @discardableResult
    func registerLiveActivity(token: String, sessionIDs: [String], startedAgo: TimeInterval) async -> String? {
        guard let registration, liveActivitiesUnsupportedInstallation != registration.installationID,
              !sessionIDs.isEmpty else { return nil }
        let routeExists = await sendLiveActivity(
            LiveActivityRegistration(
                pushToken: token,
                sessionIDs: Array(sessionIDs.prefix(6)),
                startedAgo: Self.liveActivityStartedAgo(startedAgo)
            ),
            method: "PUT",
            registration: registration
        )
        return routeExists == true ? registration.installationID : nil
    }

    /// How long ago an activity started, as the relay is told: never
    /// negative (the clock moved back) and never unreadable.
    nonisolated static func liveActivityStartedAgo(_ startedAgo: TimeInterval) -> TimeInterval {
        startedAgo.isFinite ? max(0, startedAgo) : 0
    }

    /// The activity ended on the phone: the relay forgets its token.
    func unregisterLiveActivity(token: String) async {
        guard let registration, liveActivitiesUnsupportedInstallation != registration.installationID else { return }
        await sendLiveActivity(LiveActivityRemoval(pushToken: token), method: "DELETE", registration: registration)
    }

    /// Gives the relay this iPhone's push-to-start token for turn cards
    /// (#3605), and the language their start alert is written in, so a turn
    /// sent from Conduit for desktop shows on the Lock Screen. Nil `token`
    /// takes it back. Returns the installation that took it (or forgot it),
    /// nil when the relay didn't answer or has no route for it yet.
    func setLiveActivityStartToken(_ token: String?, language: String) async -> String? {
        guard let registration else { return nil }
        do {
            let path = "/v1/installations/\(registration.installationID)/live-activities/start-token"
            let request = try jsonRequest(
                path: path,
                method: token == nil ? "DELETE" : "PUT",
                body: LiveActivityStartToken(pushToken: token, language: token == nil ? nil : language),
                credential: registration.credential
            )
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else { return nil }
            return registration.installationID
        } catch {
            return nil
        }
    }

    /// Sends a token's registration or removal; for a registration, what
    /// its answer says about the relay's route (nil when it says nothing).
    @discardableResult
    private func sendLiveActivity<Body: Encodable>(_ body: Body, method: String, registration: StoredRegistration) async -> Bool? {
        do {
            let request = try jsonRequest(
                path: "/v1/installations/\(registration.installationID)/live-activities",
                method: method,
                body: body,
                credential: registration.credential
            )
            let (_, response) = try await URLSession.shared.data(for: request)
            // Only a registration's answer says whether the relay has the
            // route.
            guard method == "PUT", let status = (response as? HTTPURLResponse)?.statusCode,
                  let routeExists = Self.liveActivityRouteExists(registrationStatus: status) else { return nil }
            if !routeExists {
                liveActivitiesUnsupportedInstallation = registration.installationID
            }
            return routeExists
        } catch {
            // The activity still updates while Conduit runs.
            return nil
        }
    }

    /// Answers a plugin-minted clarify decision through the relay. The gateway
    /// polls the relay for this answer while its clarify middleware blocks, so
    /// the agent thread unblocks exactly as if `clarify.respond` had been used.
    @discardableResult
    func respondToRelayDecision(
        requestId: String,
        answer: String
    ) async throws -> RelayDecisionOutcome {
        let body = Self.respondBody(
            requestID: requestId,
            answer: answer,
            relayGatewayID: relayGatewayID(forRequestID: requestId)
        )
        switch try await relayDecisionRespond(requestId: requestId, body: body) {
        case .accepted: return .answered
        case .alreadyLocked: return .alreadyAnsweredElsewhere
        case .released: return .released
        case .noLongerActive: return .noLongerActive
        }
    }

    /// Answers ONE question of a batch relay decision. Requires a relay +
    /// notifier pair that ships the batch decision contract; a batch card only
    /// exists when the batch-capable plugin pushed it. An empty `answer`
    /// leaves a form's question blank (`blankAnswer`).
    @discardableResult
    func respondToRelayDecisionQuestion(
        requestId: String,
        questionId: String,
        answer: String
    ) async throws -> RelayQuestionOutcome {
        var answer = answer
        if answer.isEmpty {
            let sealed = relayGatewayID(forRequestID: requestId).flatMap { gatewayID in
                NotificationE2E.currentRecord(gatewayID: gatewayID, installationID: registration?.installationID, records: Self.e2eKeyStore.records())
            } != nil
            // The relay may have been updated since it last said what it takes.
            if !sealed, relayMeta?.capabilities.contains(Self.clarifySkipCapability) != true { await refreshMeta() }
            answer = Self.blankAnswer(sealed: sealed, relayCapabilities: relayMeta?.capabilities)
        }
        let body = Self.respondBody(
            requestID: requestId,
            answer: answer,
            questionID: questionId,
            relayGatewayID: relayGatewayID(forRequestID: requestId)
        )
        switch try await relayDecisionRespond(
            requestId: requestId,
            body: body
        ) {
        case .accepted(let remaining): return .locked(remaining: remaining)
        case .alreadyLocked: return .questionAlreadyLocked
        case .released: return .decisionReleased
        case .noLongerActive: return .noLongerActive
        }
    }

    /// The relay takes a blank answer to one question of a batch, a form's
    /// field left empty (relay 0.18).
    nonisolated static let clarifySkipCapability = "clarify-skip"
    /// What a blank goes as where the relay can't take one: Hermes reads it
    /// as the answer.
    nonisolated static let leftBlankAnswer = "(left blank)"

    /// What a question left blank sends through the relay: empty, sealed for
    /// an encrypted pairing (any relay takes that) or plain to a relay that
    /// takes a blank; else `leftBlankAnswer`.
    nonisolated static func blankAnswer(sealed: Bool, relayCapabilities: [String]?) -> String {
        sealed || relayCapabilities?.contains(clarifySkipCapability) == true ? "" : leftBlankAnswer
    }

    /// The relay takes a plaintext clarify answer of at most this many
    /// UTF-16 units once trimmed (relay MAX_ANSWER_CHARS). Sealed, an answer
    /// this long also stays under its sealed-answer cap.
    nonisolated static let maximumDecisionAnswerCharacters = 2_000

    /// Why `answer` can't go through the relay, checked before it's sealed.
    nonisolated static func decisionAnswerError(_ answer: String) -> RelayDecisionError? {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.utf16.count > maximumDecisionAnswerCharacters ? .answerTooLarge : nil
    }

    /// A refused answer: the relay says 413 `answer_too_large` for one
    /// over its limits.
    nonisolated static func decisionError(status: Int, data: Data) -> RelayDecisionError {
        if status == 413 { return .answerTooLarge }
        return .server(status)
    }

    /// Shared relay decision POST. Contract: 200 = accepted (body may carry
    /// `remaining`), 404 = unknown decision, 409 = already locked, 410 =
    /// decision released by the native path.
    private func relayDecisionRespond(
        requestId: String,
        body: [String: String]
    ) async throws -> RelayRespondOutcome {
        guard let registration else { throw RelayDecisionError.unregistered }
        if let answer = body["answer"], let error = Self.decisionAnswerError(answer) { throw error }
        var request = URLRequest(url: try authenticatedRelayURL("/v1/decisions/\(requestId)/respond"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(registration.credential)", forHTTPHeaderField: "Authorization")
        let records = Self.e2eKeyStore.readRecords()
        let sealed = try Self.sealedRespondBody(
            body,
            requestID: requestId,
            installationID: registration.installationID,
            records: records ?? []
        )
        if sealed["answer"] != nil, sealed == body,
           Self.rowCardAnswerRefused(context: rowCardSealContext(forRequestID: requestId), body: body,
                                     installationID: registration.installationID, records: records) {
            throw RelayDecisionError.needsReconnect
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: sealed)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw RelayDecisionError.transport(AppLocalization.string("invalid response", table: .notifications))
            }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let remaining = json?["remaining"] as? [String]
            switch http.statusCode {
            case 200:
                return .accepted(remaining: remaining)
            case 404:
                return .noLongerActive
            case 409:
                return .alreadyLocked
            case 410:
                return .released
            default:
                throw Self.decisionError(status: http.statusCode, data: data)
            }
        } catch let error as RelayDecisionError {
            throw error
        } catch {
            throw RelayDecisionError.transport(UserFacingError.message(for: error))
        }
    }

    func enable() async {
        // The Enable button is disabled while working, but a second tap can
        // land before that state reaches the view.
        guard !isWorking, !isPairing else { return }
        lastError = nil
        relayNotice = nil
        preferences.enabled = true
        isWorking = true
        defer { isWorking = false }
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
            await refresh()
            guard granted || authorizationStatus == .authorized || authorizationStatus == .provisional else {
                throw PushNotificationError.permissionDenied
            }
            let token = try await requestDeviceToken()
            try await register(deviceToken: token)
        } catch {
            lastError = UserFacingError.message(for: error)
        }
    }

    func disable() async {
        // Same one-operation-at-a-time rule as enable(), so a revoke never
        // interleaves with an in-flight registration. A tap that lands
        // mid-operation is dropped rather than queued; the button is
        // disabled while working or pairing, so this only catches the race
        // window. Not mid-pairing: the plugin would claim for a revoked
        // installation.
        guard !isWorking, !isPairing else { return }
        lastError = nil
        relayNotice = nil
        isWorking = true
        defer { isWorking = false }
        await revokeRegistration()
        preferences.enabled = false
    }

    /// True while this phone is registered with a relay other than the one
    /// saved in Settings, i.e. a move was saved but hasn't succeeded yet.
    var relayMovePending: Bool {
        guard let registration else { return false }
        return !Self.isSameRelay(registration.relayURL, configuredRelayURL)
    }

    /// Moves this phone to the configured relay after the user changes it
    /// in Settings (#255). It registers with the new relay first and only
    /// then revokes the installation on the old one, so a relay that is
    /// unreachable or refused leaves the working registration in place.
    /// With notifications off there is nothing to move; the next
    /// `enable()` uses the new relay.
    func applyRelayChange() async {
        // One move at a time: overlapping moves would each register, and
        // all but the last installation would be orphaned on the new relay.
        guard !isWorking else { return }
        // A pairing in flight claims for the current installation; the move
        // waits for it rather than being dropped.
        while isPairing {
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return }
        }
        guard !isWorking else { return }
        // A failure against the previous relay no longer describes the
        // current setup, whether or not there is a registration to move.
        lastError = nil
        guard let previous = registration, relayMovePending else {
            await refreshMeta()
            return
        }
        guard RelayTransportPolicy.allowsCredentialTransport(configuredRelayURL) else {
            lastError = RelayDecisionError.insecureTransport.localizedDescription
            return
        }
        relayNotice = nil
        isWorking = true
        defer { isWorking = false }
        do {
            let token = try await requestDeviceToken()
            // Cleared so `register` creates an installation on the
            // configured relay instead of updating the old one.
            registration = nil
            try await register(deviceToken: token)
        } catch {
            // Still registered with the old relay, which keeps working;
            // Settings offers the move again.
            registration = previous
            lastError = UserFacingError.message(for: error)
            return
        }
        await revokeInstallation(previous)
        removeEncryptionKeys(installationID: previous.installationID)
        relayMeta = nil
        relayMetaFetchFailed = false
        relayLacksMetaRoute = false
        pairingCode = nil
        pairingExpiry = nil
        // Gateway discriminators belong to the old relay; echoing one to
        // the new relay could only fail or mis-route.
        relayGatewayIDsByRequestID.removeAll()
        relayGatewayIDOrder.removeAll()
        relayNotice = AppLocalization.string("Moved to the new relay. Pair each Hermes profile again to keep receiving notifications.", table: .notifications)
        await refreshMeta()
    }

    /// Best-effort revoke on the issuing relay, then drop the local
    /// credential either way: a later enable creates a fresh, revocable
    /// installation rather than retaining stale state.
    private func revokeRegistration() async {
        if let registration {
            await revokeInstallation(registration)
            removeEncryptionKeys(installationID: registration.installationID)
        }
        registration = nil
        watchRingsForAnotherIPhone = false
        KeychainHelper.clearPushRegistration()
    }

    /// Drops these pairings from this iPhone's relay installation (relay
    /// 0.28+), one by one: the ids the relay took, an answer for one already
    /// gone included. Their hosts' pushes are refused from then on.
    /// `stillDrops` asks again just before each one goes: a dashboard saved
    /// again while the sweep ran keeps its pairing (issue 2811).
    func dropRelayPairings(_ gatewayIDs: [String], stillDrops: (String) -> Bool = { _ in true }) async -> Set<String> {
        guard let registration,
              let base = Self.requestRelayURL(issuer: registration.relayURL, configured: configuredRelayURL) else { return [] }
        var dropped = Set<String>()
        for gatewayID in gatewayIDs where RemovedDashboardPairings.isRelayGatewayID(gatewayID) {
            // Every DELETE goes to the relay that issued the credential, and
            // stops once notifications registered again (another relay, a
            // new credential): the old one never goes to the new relay.
            guard let current = self.registration, current.installationID == registration.installationID,
                  current.credential == registration.credential, current.relayURL == registration.relayURL else { break }
            guard stillDrops(gatewayID) else { continue }
            let url = base.appending(path: "/v1/installations/\(registration.installationID)/gateways/\(gatewayID)")
            guard RelayTransportPolicy.allowsCredentialTransport(url) else { break }
            var request = authorizedRequest(url: url, credential: registration.credential)
            request.httpMethod = "DELETE"
            guard let (_, response) = try? await URLSession.shared.data(for: request) else { break }
            if (response as? HTTPURLResponse)?.statusCode == 204 { dropped.insert(gatewayID) }
        }
        return dropped
    }

    /// Best-effort DELETE of `installation` on the relay that issued it.
    private func revokeInstallation(_ installation: StoredRegistration) async {
        guard let base = Self.requestRelayURL(issuer: installation.relayURL, configured: configuredRelayURL) else {
            return
        }
        let url = base.appending(path: "/v1/installations/\(installation.installationID)")
        guard RelayTransportPolicy.allowsCredentialTransport(url) else { return }
        var request = authorizedRequest(url: url, credential: installation.credential)
        request.httpMethod = "DELETE"
        _ = try? await URLSession.shared.data(for: request)
    }

    func setPreference(_ keyPath: WritableKeyPath<ConduitNotificationPreferences, Bool>, enabled: Bool) async {
        await setPreferences { $0[keyPath: keyPath] = enabled }
    }

    func setDetail(_ detail: NotificationDetail) async {
        await setPreferences { $0.detail = detail }
    }

    func setSound(_ sound: NotificationSound) async {
        await setPreferences { $0.sound = sound }
    }

    private func setPreferences(_ change: (inout ConduitNotificationPreferences) -> Void) async {
        change(&preferences)
        // Queued behind any update on its way: two quick switches never
        // race, so the relay can't end on the older preferences.
        guard let update = queueRegistrationUpdate() else { return }
        do {
            try await update.value
        } catch {
            lastError = UserFacingError.message(for: error)
        }
    }

    /// Creates a pairing code bound to the given dashboard. The identity is
    /// REQUIRED (#148): new pairings are always dashboard-scoped so the relay
    /// can stamp every later push with an owner. (Pre-existing unscoped
    /// pairings remain routable through the legacy compatibility policy —
    /// Conduit just never creates new ones.)
    func createPairingCode(dashboardID: UUID) async {
        // Not mid-move: a code created against the old relay would be
        // cleared (and useless) once the move lands. Not mid-pairing either.
        guard !isWorking, !isPairing else { return }
        pairingCode = nil
        pairingExpiry = nil
        lastError = nil
        guard let registration else {
            lastError = AppLocalization.string("Turn on notifications on this device before creating a pairing code.", table: .notifications)
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            let pairing = try await requestPairingCode(registration: registration, dashboardID: dashboardID)
            pairingCode = pairing.pairingCode
            pairingExpiry = pairing.expiresAt
        } catch {
            lastError = UserFacingError.message(for: error)
        }
    }

    /// A new one-time pairing code from the relay, bound to `dashboardID`.
    private func requestPairingCode(registration: StoredRegistration, dashboardID: UUID) async throws -> PairingResponse {
        var request = authorizedRequest(
            url: try authenticatedRelayURL("/v1/installations/\(registration.installationID)/pairings"),
            credential: registration.credential
        )
        request.httpMethod = "POST"
        // Bind the pairing to the dashboard (#148): the relay persists
        // this UUID at claim time, and every later push derived from that
        // gateway credential is stamped with it. Older relays ignore the
        // body, which keeps pre-dashboard relays working.
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(PairingCreateRequest(dashboardID: dashboardID.uuidString))
        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response: response, data: data)
        return try JSONDecoder().decode(PairingResponse.self, from: data)
    }

    /// This iPhone's relay installation, which a profile's pairing names.
    var installationID: String? { registration?.installationID }

    // MARK: - Guest notifications (guest access stage 3)

    /// A pairing code for a guest's notifications from one owner, minted under that owner's own
    /// `dashboardID` (a UUID made for this pairing only). Turns notifications on first when this
    /// device has no relay registration, asking iOS as the full app does.
    func guestPairing(dashboardID: UUID) async throws -> (code: String, relayURL: URL, installationID: String) {
        if registration == nil { await enable() }
        guard let registration else { throw PushNotificationError.permissionDenied }
        let relayAtStart = relayURL
        // The first key freezes the keyless pairings plaintext may still come from (#431): read
        // the relay's list first, so a dashboard here that sends plaintext keeps its words.
        if relayMeta == nil { await refreshMeta() }
        // A relay change during that read: this registration's credential is never sent to another relay.
        guard relayURL == relayAtStart, self.registration?.installationID == registration.installationID, !isPairing else {
            throw PushNotificationError.permissionDenied
        }
        let relay = relayURL
        // Held as the dashboard pairing holds it, so a relay change waits for this request.
        isPairing = true
        defer { isPairing = false }
        let pairing = try await requestPairingCode(registration: registration, dashboardID: dashboardID)
        return (pairing.pairingCode, relay, registration.installationID)
    }

    /// Saves a guest pairing's key under the gateway the owner's reply named. Its profile is nil:
    /// a guest push names its bot inside, never a profile of a dashboard here.
    @discardableResult
    func saveGuestKey(kid: String, secret: Data, installationID: String, gatewayID: String, dashboardID: UUID) -> Bool {
        // Notifications turned off, or moved relays, while the owner claimed the code: that
        // installation's keys are gone, so none is saved for it.
        guard registration?.installationID == installationID else { return false }
        let record = E2EKeyRecord(kid: kid, secret: secret, installationID: installationID, gatewayID: gatewayID,
                                  dashboardID: dashboardID.uuidString, profile: nil, createdAt: Date())
        let markerWasSet = NotificationSharedSettings.keysProvisioned
        // A store that can't be read (locked) isn't known to be empty: nothing is saved, as for a dashboard's key.
        guard let existing = Self.e2eKeyStore.readRecords() else { return false }
        let firstKey = existing.isEmpty
        if firstKey {
            // The first key on this iPhone, as a dashboard's would: it freezes the keyless pairings
            // plaintext may still come from, from the relay's list.
            guard let relayMeta else { return false }
            NotificationSharedSettings.knownGatewayIDs = NotificationE2E.knownGatewayIDs(
                listed: Set(relayMeta.gateways.map(\.id)),
                previous: NotificationSharedSettings.knownGatewayIDs,
                holdsKeys: markerWasSet
            )
        }
        // The marker first: with it unwritten, no key may be stored.
        guard NotificationSharedSettings.markKeysProvisioned() else { return false }
        guard Self.e2eKeyStore.save(record) else {
            // No key stored after all: a marker this save set would refuse every plaintext push.
            if firstKey && !markerWasSet { NotificationSharedSettings.clearKeysProvisioned() }
            return false
        }
        return true
    }

    func removeGuestKey(kid: String) {
        Self.e2eKeyStore.remove(kid: kid)
    }

    func dropGuestPairing(kid: String) async {
        let records = Self.e2eKeyStore.records()
        guard let gatewayID = records.first(where: { $0.kid == kid })?.gatewayID,
              registration?.installationID == records.first(where: { $0.kid == kid })?.installationID,
              !records.contains(where: { $0.kid != kid && $0.gatewayID == gatewayID }) else { return }
        await dropGuestGateway(gatewayID)
    }

    func dropGuestGateway(_ gatewayID: String) async {
        _ = await dropRelayPairings([gatewayID])
    }

    func holdsGuestKey(kid: String) -> Bool {
        Self.e2eKeyStore.records().contains { $0.kid == kid }
    }

    static let pairPath = "/api/plugins/conduit_push/pair"
    static let pairRemovePath = "/api/plugins/conduit_push/pair/remove"
    static let pairMainPath = "/api/plugins/conduit_push/pair/main"

    /// The plugin's `GET /e2e` for `profile`, answering for this device's own
    /// pairing when the profile notifies several devices (issue 2758). An
    /// older plugin ignores the query and answers for its one pairing.
    static func e2eStatusPath(profile: String, installationID: String?) -> String {
        let path = DashboardPath.withProfile(e2ePath, profile: profile)
        guard let installationID, !installationID.isEmpty,
              let encoded = installationID.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-")))
        else { return path }
        return path + (path.contains("?") ? "&" : "?") + "installation_id=\(encoded)"
    }

    /// One device a profile's notifications go to, from `GET /e2e`'s
    /// `devices` (plugin 0.178+, issue 2758). The main one rings for calls
    /// and is the one the phone's tools reach.
    struct PairedDevice: Equatable, Identifiable {
        let installationID: String
        let name: String?
        let isMain: Bool
        let relayRejected: Bool
        var id: String { installationID }
    }

    /// The devices left after a remove or a new main device; nil for any
    /// body but a success, so a refusal never reads as an empty list.
    static func changedDevices(response: [String: Any]) -> [PairedDevice]? {
        guard response["ok"] as? Bool == true, let devices = response["devices"] as? [[String: Any]] else { return nil }
        return pairedDevices(status: ["paired": true, "devices": devices])
    }

    static func pairedDevices(status: [String: Any]) -> [PairedDevice] {
        guard status["paired"] as? Bool == true, let listed = status["devices"] as? [[String: Any]] else { return [] }
        return listed.compactMap { entry in
            guard let installationID = entry["installation_id"] as? String, !installationID.isEmpty else { return nil }
            let name = (entry["device_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return PairedDevice(installationID: installationID, name: name?.isEmpty == false ? name : nil,
                                isMain: entry["main"] as? Bool == true, relayRejected: entry["relay_rejected"] as? Bool == true)
        }
    }

    /// What this device is called in a profile's list of paired devices.
    static var pairingDeviceName: String { UIDevice.current.name }
    /// Past the host's own wait: it claims the code at the relay with a
    /// 15 s timeout (dashboard/api/pairing.py PAIR_TIMEOUT_S), then writes the pairing.
    /// Giving up first would leave the host paired with no key handed over.
    static let pairTimeoutMilliseconds = 25_000

    /// Who a profile's notifications go to, from the plugin's
    /// `GET /e2e?profile=` answer.
    enum ProfilePairing: Equatable {
        case unpaired
        case thisDevice
        /// Another iPhone, or this one before it re-registered.
        case otherDevice
    }

    static func profilePairing(status: [String: Any], installationID: String) -> ProfilePairing {
        guard status["paired"] as? Bool == true else { return .unpaired }
        // Asked with e2eStatusPath, a profile that notifies this device among
        // others answers for this device's own pairing (issue 2758).
        return status["installation_id"] as? String == installationID ? .thisDevice : .otherDevice
    }

    /// Pairs `profile` on the dashboard's host without a code to type
    /// (plugin 0.24+): a new code from the relay goes to the plugin over
    /// the signed-in dashboard connection, and the plugin claims it, the
    /// same claim `hermes conduit-push pair` makes. `request` reaches that
    /// dashboard. Returns the relay gateway id the plugin claimed, when it
    /// says.
    ///
    /// The device pairs besides the ones the profile notifies already
    /// (`also`, plugin 0.178+, issue 2758); an older plugin moves the
    /// profile's pairing here instead. `automatically`: Conduit pairing on
    /// connect, which the plugin refuses for a device someone removed.
    @discardableResult
    func pairProfile(
        _ profile: String,
        dashboardID: UUID,
        automatically: Bool = false,
        request: (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]
    ) async throws -> String? {
        // Not mid-move: a code from the old relay is useless once the move lands.
        guard !isWorking, !isPairing, let registration else { throw DashboardTicketBridgeError.notReady }
        // One pairing at a time: the button and the automatic one can't
        // overlap. Its own flag, so the notifications switch doesn't read
        // "Updating" meanwhile.
        isPairing = true
        defer { isPairing = false }
        // The relay the code is minted at is the one the host claims it at,
        // even if a relay move lands meanwhile.
        let relay = relayURL
        let pairing = try await requestPairingCode(registration: registration, dashboardID: dashboardID)
        guard self.registration?.installationID == registration.installationID else {
            throw DashboardTicketBridgeError.notReady
        }
        let body: [String: Any] = [
            "pairing_code": pairing.pairingCode, "relay_url": relay.absoluteString,
            "also": true, "auto": automatically, "installation_id": registration.installationID,
            "device_name": Self.pairingDeviceName,
        ]
        let response = try await request(DashboardPath.withProfile(Self.pairPath, profile: profile), "POST", body)
        // Notifications turned off or moved meanwhile: that installation is
        // gone, so its pairing is nothing to confirm or refresh.
        guard self.registration?.installationID == registration.installationID else {
            throw DashboardTicketBridgeError.notReady
        }
        guard response["ok"] as? Bool == true, response["installation_id"] as? String == registration.installationID else {
            throw DashboardTicketBridgeError.requestFailed(AppLocalization.string("The plugin didn't confirm the pairing.", table: .notifications))
        }
        await refreshMeta()
        return response["gateway_id"] as? String
    }

    func didReceiveDeviceToken(_ tokenData: Data) {
        let token = tokenData.map { String(format: "%02x", $0) }.joined()
        deviceToken = token
        tokenContinuation?.resume(returning: token)
        tokenContinuation = nil
        // Every launch and return to the front asks for the token; only a
        // new one goes to the relay, which shares one budget for device
        // changes across all phones. Registrations saved before the token
        // was recorded send it once. One that fails shows in Settings >
        // Notifications and goes again the next time Conduit comes to the
        // front.
        if registration?.deviceToken == token {
            clearTokenUpdateError()
            return
        }
        observeTokenUpdate(queueRegistrationUpdate(deviceToken: token))
    }

    private var tokenUpdateError: String?

    /// A token update that fails shows in Settings until one goes.
    private func observeTokenUpdate(_ update: Task<Void, Error>?) {
        guard let update else { return }
        Task { [weak self] in
            guard let self else { return }
            switch await update.result {
            case .failure(let error):
                lastError = UserFacingError.message(for: error)
                tokenUpdateError = lastError
            case .success:
                clearTokenUpdateError()
            }
        }
    }

    /// A token the relay has clears the failure a refresh left, not another.
    private func clearTokenUpdateError() {
        if tokenUpdateError != nil, lastError == tokenUpdateError { lastError = nil }
        tokenUpdateError = nil
    }

    /// Asks iOS for this launch's push token, and again each time Conduit
    /// comes to the front. The token can change (a restore, a new phone),
    /// and a relay still sending to the old one gets 200 from Apple while
    /// nothing reaches this phone (notifier #119).
    func refreshDeviceTokenAtLaunch() {
        // Turning notifications on later asks for the token itself.
        guard registration != nil else { return }
        if becomeActiveObserver.token == nil {
            becomeActiveObserver.token = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.requestCurrentDeviceToken()
                    self?.refreshMetaIfUnknown()
                }
            }
        }
        requestCurrentDeviceToken()
        refreshMetaIfUnknown()
    }

    /// Whether the relay sends locates decides what happens to the location
    /// push token, so it's asked at launch (and on return while unknown),
    /// not only when Settings > Notifications opens (notifier #287). Once
    /// known, a token change an earlier update failed to send goes again
    /// (nothing is sent when nothing changed).
    private func refreshMetaIfUnknown() {
        guard registration != nil, !isFetchingMeta, !relayLacksMetaRoute else { return }
        guard relayMeta == nil else {
            queueRegistrationUpdate()
            return
        }
        Task { await refreshMeta() }
    }

    /// Removed with the service (only tests make more than one).
    private let becomeActiveObserver = NotificationObserverToken()

    private func requestCurrentDeviceToken() {
        guard registration != nil else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    func didFailToRegister(_ error: Error) {
        if tokenContinuation == nil {
            // A launch or return-to-front refresh: shown in Settings >
            // Notifications, and the next return asks again.
            pushTokenLogger.error("Push token refresh failed: \(LogRedaction.message(error), privacy: .public)")
            if registration != nil {
                lastError = UserFacingError.message(for: error)
                tokenUpdateError = lastError
            }
        }
        failTokenRequest(error)
    }

    private func failTokenRequest(_ error: Error) {
        tokenContinuation?.resume(throwing: error)
        tokenContinuation = nil
    }

    /// The nonce in the relay's registration challenge push, or nil.
    nonisolated static func tokenChallenge(in userInfo: [AnyHashable: Any]) -> String? {
        guard let nonce = userInfo["conduit_token_challenge"] as? String,
              nonce.utf8.count == 43,
              nonce.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") })
        else { return nil }
        return nonce
    }

    /// A challenge push arrived; one nobody is waiting for is dropped.
    func receiveTokenChallenge(_ nonce: String) {
        guard awaitingTokenChallenge else { return }
        if let continuation = tokenChallengeContinuation {
            tokenChallengeContinuation = nil
            continuation.resume(returning: nonce)
        } else {
            receivedTokenChallenge = nonce
        }
    }

    private func failTokenChallenge(_ error: Error) {
        tokenChallengeContinuation?.resume(throwing: error)
        tokenChallengeContinuation = nil
    }

    /// Asks the relay to push a nonce to `deviceToken` and waits for it.
    private func proveDeviceToken(_ deviceToken: String, timeout: Duration = .seconds(20)) async throws -> String {
        while awaitingTokenChallenge {
            await withCheckedContinuation { tokenProofWaiters.append($0) }
        }
        // A caller that gave up while it waited doesn't start a proof.
        try Task.checkCancellation()
        awaitingTokenChallenge = true
        receivedTokenChallenge = nil
        defer {
            awaitingTokenChallenge = false
            receivedTokenChallenge = nil
            let waiters = tokenProofWaiters
            tokenProofWaiters = []
            waiters.forEach { $0.resume() }
        }
        let body = TokenChallengeRequest(bundleID: bundleID, deviceToken: deviceToken, environment: "production")
        var request = try jsonRequest(path: "/v1/token-challenges", method: "POST", body: body)
        // The whole proof stays near the push wait, not URLSession's minute.
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response: response, data: data)
        // The push can beat the relay's answer.
        if let nonce = receivedTokenChallenge { return nonce }
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.failTokenChallenge(PushNotificationError.tokenProofTimeout)
        }
        defer { timeoutTask.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            tokenChallengeContinuation = continuation
        }
    }

    /// The relay wants proof that this phone holds the device token (0.16+).
    nonisolated static func requiresTokenProof(response: URLResponse, data: Data) -> Bool {
        guard (response as? HTTPURLResponse)?.statusCode == 403 else { return false }
        return (try? JSONDecoder().decode(RelayErrorBody.self, from: data))?.error == "token_proof_required"
    }

    func receiveNotificationPayload(_ userInfo: [AnyHashable: Any], reply: String? = nil) {
        let records = Self.e2eKeyStore.records()
        let evaluation = NotificationE2E.evaluate(
            userInfo,
            records: records,
            knownGatewayIDs: NotificationSharedSettings.knownGatewayIDs,
            keysProvisioned: NotificationSharedSettings.keysProvisioned
        )
        if Self.isRoomInvitePush(userInfo) {
            // An invite opens its join card, not a chat, under the same
            // rules: a sealed one from its verified content, once.
            guard let invite = Self.roomInviteTarget(for: evaluation, userInfo: userInfo) else { return }
            if case .verified(let verified) = evaluation {
                guard Self.e2eSeenStore.insert(verified.envelope.replayKey, namespace: "routed") else { return }
            }
            pendingRoomInvite = invite
            return
        }
        if Self.isFeedReportPush(userInfo) {
            // A feed's report opens the report, not a chat, under the same rules.
            guard let report = Self.feedReportTarget(for: evaluation, userInfo: userInfo) else { return }
            if case .verified(let verified) = evaluation {
                guard Self.e2eSeenStore.insert(verified.envelope.replayKey, namespace: "routed") else { return }
            }
            pendingFeedReport = report
            return
        }
        guard var target = Self.target(for: evaluation, userInfo: userInfo) else { return }
        if case .verified(let verified) = evaluation {
            // A sealed message routes once: a replay of it can't open
            // anything after the original was tapped.
            guard Self.e2eSeenStore.insert(verified.envelope.replayKey, namespace: "routed") else { return }
        }
        if !preferences.decisionCards, target.decision != nil {
            // Encrypted pushes always carry the card (the relay can't strip
            // it); the preference still decides whether Conduit uses it.
            target = ConduitNotificationTarget(
                profile: target.profile,
                profileName: target.profileName,
                sessionId: target.sessionId,
                durableSessionID: target.durableSessionID,
                dashboardID: target.dashboardID,
                hasMalformedDashboardID: target.hasMalformedDashboardID,
                relayGatewayID: target.relayGatewayID,
                type: target.type,
                decision: nil,
                call: target.call,
                roomID: target.roomID
            )
        }
        // Reply only on a push that offers it; a room's goes to the room unsent.
        if let reply, ChatReplyNotifications.offersReply(type: target.type, sessionID: target.sessionId, roomID: target.roomID) {
            target.reply = reply
        }
        retainRelayGatewayID(for: target)
        if case .verified = evaluation { persistEncryptedGatewayID(for: target) }
        route(target)
    }

    /// Where a Pulse push's Quiet for today is for: a push that verifies,
    /// through a relay gateway whose host's plugin takes it (as the
    /// extension decided when it gave the push the button). Nil for
    /// anything else, which the button never acts on.
    func pulseQuietTarget(_ userInfo: [AnyHashable: Any]) -> PulseQuietTarget? {
        guard case .verified(let verified) = NotificationE2E.evaluate(
                  userInfo,
                  records: Self.e2eKeyStore.records(),
                  knownGatewayIDs: NotificationSharedSettings.knownGatewayIDs,
                  keysProvisioned: NotificationSharedSettings.keysProvisioned
              ),
              PulseNotifications.offersQuietToday(
                  titleLabel: verified.content["title_label"] as? String,
                  gatewayID: verified.record.gatewayID,
                  quietGateways: NotificationSharedSettings.pulseQuietGateways
              )
        else { return nil }
        return PulseQuietTarget(dashboardID: verified.record.dashboardID, gatewayID: verified.record.gatewayID)
    }

    /// What an approval notification's Approve or Reject answers (issue
    /// 3548): the push's chat, profile, dashboard and relay gateway, and the
    /// command it showed. Approve only on a push that verifies and carries
    /// the command (as the extension decided when it gave it the button);
    /// Reject on any approval push whose plugin takes it, a keyless
    /// pairing's too. Each sealed push answers once. Nil for anything else,
    /// which the buttons never act on.
    func approvalAnswerTarget(_ userInfo: [AnyHashable: Any], approve: Bool) -> ApprovalAnswerTarget? {
        Self.approvalAnswerTarget(userInfo, approve: approve, records: Self.e2eKeyStore.records(),
                                  knownGatewayIDs: NotificationSharedSettings.knownGatewayIDs,
                                  keysProvisioned: NotificationSharedSettings.keysProvisioned,
                                  seen: Self.e2eSeenStore)
    }

    /// The confirmation a push that verifies is about, to open its panel;
    /// opening it leaves the push's one answer unspent.
    func confirmTarget(_ userInfo: [AnyHashable: Any]) -> ApprovalAnswerTarget? {
        let target = Self.approvalAnswerTarget(userInfo, approve: false, records: Self.e2eKeyStore.records(),
                                               knownGatewayIDs: NotificationSharedSettings.knownGatewayIDs,
                                               keysProvisioned: NotificationSharedSettings.keysProvisioned,
                                               seen: E2ESeenStore(url: nil))
        return target?.confirmID == nil ? nil : target
    }

    /// What Approve or Reject on `userInfo` answers, from its verified data
    /// only; nil when it can't answer: Approve on a push that showed no
    /// command, a push that doesn't verify, or one already answered (each
    /// sealed push answers once, by its replay key in `seen`).
    static func approvalAnswerTarget(_ userInfo: [AnyHashable: Any], approve: Bool, records: [E2EKeyRecord],
                                     knownGatewayIDs: Set<String>, keysProvisioned: Bool, seen: E2ESeenStore,
                                     now: Date = Date()) -> ApprovalAnswerTarget? {
        let evaluation = NotificationE2E.evaluate(
            userInfo,
            records: records,
            knownGatewayIDs: knownGatewayIDs,
            keysProvisioned: keysProvisioned,
            now: now
        )
        let routing: [String: Any]
        var replayKey: String?
        switch evaluation {
        case .verified(let verified):
            // A confirmation (issue 5409): Approve only on one that carried all it covers.
            if let confirm = ApprovalNotifications.confirm(type: verified.type, content: verified.content) {
                if approve, confirm.shown == nil { return nil }
                guard seen.insert(verified.envelope.replayKey, namespace: "answered", now: now) else { return nil }
                return ApprovalAnswerTarget(dashboardID: verified.record.dashboardID, gatewayID: verified.record.gatewayID,
                                            profile: verified.content["profile"] as? String ?? verified.record.profile,
                                            sessionID: confirm.id, commandSHA: nil, confirmID: confirm.id)
            }
            guard verified.type == "approval.needed" else { return nil }
            routing = verified.routingPayload
            replayKey = verified.envelope.replayKey
        case .legacy:
            routing = NotificationE2E.plaintextRouting(userInfo)
            guard routing["type"] as? String == "approval.needed", !approve else { return nil }
        case .untrusted:
            return nil
        }
        let decision = routing["decision"] as? [String: Any]
        guard ApprovalNotifications.takesAnswers(decision),
              let session = (decision?["session_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !session.isEmpty else { return nil }
        let shown = replayKey == nil ? nil : ApprovalNotifications.shownCommand(decision)
        if approve, shown == nil { return nil }
        if let replayKey, !seen.insert(replayKey, namespace: "answered", now: now) { return nil }
        func text(_ key: String) -> String? {
            let value = (routing[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
        }
        return ApprovalAnswerTarget(dashboardID: text("dashboard_id"), gatewayID: text("gateway_id"),
                                    profile: text("profile"), sessionID: session, commandSHA: shown?.sha)
    }

    /// Quiet for today's retry stopped for a call its switch would have
    /// ended: it goes through once the call ends (ConduitApp).
    func pulseQuietAwaitsCall(_ target: PulseQuietTarget) {
        if pendingRouteAwaitsCall, let pendingTarget { clearPendingTarget(pendingTarget) }
        let pressedAt = date()
        pendingPulseQuiet = target
        pendingPulseQuietSince = pressedAt
        keepWaitingPulseQuiet(target, since: pressedAt)
        pulseQuietAttempt += 1
    }

    /// The call `target` waited for has ended: it stops waiting, and goes
    /// through if this returns true. False when a newer tap replaced it, or
    /// when the day it was pressed has ended on the phone's clock: it was
    /// Quiet for that day, and the next one isn't it.
    func takePendingPulseQuiet(_ target: PulseQuietTarget) -> Bool {
        guard pendingPulseQuiet == target else { return false }
        let pressedAt = pendingPulseQuietSince
        pendingPulseQuiet = nil
        pendingPulseQuietSince = nil
        forgetWaitingPulseQuiet()
        return pressedAt.map { Calendar.current.isDate($0, inSameDayAs: date()) } ?? false
    }

    private func keepWaitingPulseQuiet(_ target: PulseQuietTarget, since pressedAt: Date) {
        guard let keptTaps else { return }
        let quiet = WaitingPulseQuiet(dashboardID: target.dashboardID, gatewayID: target.gatewayID,
                                      waitingSince: pressedAt)
        keptTaps.set(try? JSONEncoder().encode(quiet), forKey: Self.waitingPulseQuietKey)
    }

    private func forgetWaitingPulseQuiet() {
        keptTaps?.removeObject(forKey: Self.waitingPulseQuietKey)
    }

    /// A retry that was waiting for a call when Conduit closed waits again,
    /// as a waiting tap does (`restoreWaitingTap`): not one older than
    /// `waitingTapLifetime`, nor one pressed on an earlier day, nor one kept
    /// beside a tap that waits again. That tap is the newer of the two:
    /// Conduit closed between keeping it and dropping this
    /// (`notificationRouteAwaitsCall`), and only one may take the screen.
    private func restoreWaitingPulseQuiet() {
        guard let keptTaps, pendingPulseQuiet == nil,
              let data = keptTaps.data(forKey: Self.waitingPulseQuietKey) else { return }
        let relaunchedAt = date()
        guard pendingTarget == nil,
              let quiet = try? JSONDecoder().decode(WaitingPulseQuiet.self, from: data),
              (0..<Self.waitingTapLifetime).contains(relaunchedAt.timeIntervalSince(quiet.waitingSince)),
              Calendar.current.isDate(quiet.waitingSince, inSameDayAs: relaunchedAt) else {
            forgetWaitingPulseQuiet()
            return
        }
        pendingPulseQuiet = PulseQuietTarget(dashboardID: quiet.dashboardID, gatewayID: quiet.gatewayID)
        pendingPulseQuietSince = quiet.waitingSince
        pulseQuietAttempt += 1
    }

    // MARK: Ringing calls (#449 step 2)

    /// What a VoIP push rings for (HermesNativeCalls).
    struct VoIPCall {
        /// The call, routed like a tap on its notification; nil when the
        /// push routes nowhere (no call in it, or it can't be trusted).
        let target: ConduitNotificationTarget?
        /// When the relay sent it; nil from a relay that didn't say.
        let sentAt: Date?
        /// A sealed push that already rang once.
        let replayed: Bool
    }

    /// The call a VoIP push carries, under the same end-to-end rules as a
    /// notification tap (`receiveNotificationPayload`). Synchronous: the
    /// PushKit callback reports the call before it returns.
    func receiveVoIPCall(_ userInfo: [AnyHashable: Any], now: Date = Date()) -> VoIPCall {
        let evaluation = NotificationE2E.evaluate(
            userInfo,
            records: Self.e2eKeyStore.records(),
            knownGatewayIDs: NotificationSharedSettings.knownGatewayIDs,
            keysProvisioned: NotificationSharedSettings.keysProvisioned,
            now: now
        )
        let sentAt = Self.voipSentAt(userInfo)
        guard let target = Self.target(for: evaluation, userInfo: userInfo), target.call != nil else {
            return VoIPCall(target: nil, sentAt: sentAt, replayed: false)
        }
        if case .verified(let verified) = evaluation {
            guard Self.e2eSeenStore.insert(verified.envelope.replayKey, namespace: "rang") else {
                return VoIPCall(target: target, sentAt: sentAt, replayed: true)
            }
            persistEncryptedGatewayID(for: target)
        }
        return VoIPCall(target: target, sentAt: sentAt, replayed: false)
    }

    /// The relay's `sent_at` (seconds since 1970), outside any sealed
    /// envelope.
    static func voipSentAt(_ userInfo: [AnyHashable: Any]) -> Date? {
        let direct = userInfo["conduit"] as? [String: Any]
        let nested = (userInfo["body"] as? [String: Any])?["conduit"] as? [String: Any]
        guard let seconds = (direct?["sent_at"] as? NSNumber) ?? (nested?["sent_at"] as? NSNumber) else { return nil }
        return Date(timeIntervalSince1970: seconds.doubleValue)
    }

    /// The PushKit token calls ring on; nil while the phone can't ring
    /// (CallKit is off in this storefront, or PushKit has given none).
    private(set) var voipToken: String?

    /// HermesNativeCalls has a new PushKit token, or none any more: the
    /// relay learns it with the registration.
    func updateVoIPToken(_ token: String?) {
        voipToken = token
        queueRegistrationUpdate()
    }

    /// The Apple Watch's own PushKit token, which calls from Hermes ring on
    /// too (designs/hermes-calls-watch.md). Kept across launches: the Watch
    /// sends it again only when it changes.
    private(set) var watchVoIPToken: String? = UserDefaults.standard.string(forKey: PushNotificationService.watchVoIPTokenKey)
    static let watchVoIPTokenKey = "hermesCalls.watchVoIPToken"

    /// The voice a Watch call answers with, as the Watch last said (a
    /// WatchCallVoices.Voice raw value); nil from an older Watch app.
    private(set) var watchEngine: String? = UserDefaults.standard.string(forKey: PushNotificationService.watchEngineKey)
    static let watchEngineKey = "hermesCalls.watchEngine"

    /// Which Watch voices can start, as AppState last found them.
    private(set) var watchCallVoices: WatchCallVoices = UserDefaults.standard.data(forKey: PushNotificationService.watchCallVoicesKey)
        .flatMap { try? JSONDecoder().decode(WatchCallVoices.self, from: $0) } ?? WatchCallVoices()
    static let watchCallVoicesKey = "hermesCalls.watchCallVoices"

    /// The Watch app has a new PushKit token, or none any more, or another
    /// voice. It reports once a launch, to the iPhone it is with, so a token
    /// it reports goes to the relay even when this registration already
    /// holds it: the relay may have moved it to another iPhone since (a
    /// re-pair there), and the answer says so.
    func updateWatchVoIPToken(_ token: String?, engine: String?) {
        watchVoIPToken = token
        watchEngine = engine
        UserDefaults.standard.set(token, forKey: Self.watchVoIPTokenKey)
        UserDefaults.standard.set(engine, forKey: Self.watchEngineKey)
        // A Watch with no token rings nowhere, so not for another iPhone
        // either, and a registration that holds none sends nothing to say so.
        if token == nil { watchRingsForAnotherIPhone = false }
        queueRegistrationUpdate(resendWatchToken: token != nil)
    }

    func updateWatchCallVoices(_ voices: WatchCallVoices) {
        guard voices != watchCallVoices else { return }
        watchCallVoices = voices
        UserDefaults.standard.set(try? JSONEncoder().encode(voices), forKey: Self.watchCallVoicesKey)
        queueRegistrationUpdate()
    }

    /// The APNs token for the agent's on-demand locate (the Location Push
    /// extension), while background location sharing is on; nil otherwise.
    private(set) var locationToken: String?
    /// LocationBackgroundMonitor has said this launch whether there is a
    /// token: until then a nil `locationToken` means "not known yet".
    private var locationTokenReported = false

    /// LocationBackgroundMonitor has a new location push token, or none.
    func updateLocationToken(_ token: String?) {
        guard token != locationToken || !locationTokenReported else { return }
        locationToken = token
        locationTokenReported = true
        queueRegistrationUpdate()
    }

    /// The token the relay gets: only one whose relay says it sends locates.
    private var relayLocationToken: String? {
        relayMeta?.supportsLocationPush == true ? locationToken : nil
    }

    /// What an update does to the relay's location token. Until this launch
    /// has heard whether the relay sends locates, and whether there is a
    /// token (`reported`), nothing: neither is kept across launches, and
    /// taking "not heard yet" for "no" cleared the token at every launch, so
    /// locates found none (notifier #287).
    nonisolated static func locationTokenChange(registered: String?, current: String?, reported: Bool,
                                                relaySendsLocates: Bool?) -> VoIPTokenChange {
        guard let relaySendsLocates, reported || !relaySendsLocates else { return .keep }
        let wanted = relaySendsLocates ? current : nil
        if registered == wanted { return .keep }
        return wanted.map(VoIPTokenChange.set) ?? .clear
    }

    private func locationTokenChange(registered: String?) -> VoIPTokenChange {
        Self.locationTokenChange(registered: registered, current: locationToken, reported: locationTokenReported,
                                 relaySendsLocates: relayMeta?.supportsLocationPush)
    }

    private var ringingWatchVoIPToken: String? {
        Self.ringingWatchToken(phone: voipToken, watch: watchVoIPToken, engine: watchEngine, voices: watchCallVoices)
    }

    /// The Watch rings only alongside this phone (while the phone doesn't
    /// ring, the relay has neither token), and only while the voice it
    /// answers with can start: the Watch has no Classic voice to fall back
    /// on (WatchCallVoices).
    static func ringingWatchToken(phone: String?, watch: String?, engine: String?, voices: WatchCallVoices) -> String? {
        guard phone != nil, voices.rings(engine: engine) else { return nil }
        return watch
    }

    /// Every registration update goes through here, one after another,
    /// each sending the tokens and preferences as they are by then. An
    /// update still on its way may carry other ones, so whether this one has
    /// anything new is decided when its turn comes; a device token the
    /// relay hasn't accepted yet always counts as new.
    @discardableResult
    private func queueRegistrationUpdate(deviceToken: String? = nil, resendWatchToken: Bool = false) -> Task<Void, Error>? {
        guard registration != nil else { return nil }
        let previous = registrationUpdate
        let update = Task {
            _ = await previous?.result
            guard let registration else { return }
            // A token the relay hasn't accepted yet rides any later update,
            // so one that failed at launch goes again (a relay meta refresh
            // queues one); the same token twice sends once.
            let tokenChanged = (deviceToken ?? self.deviceToken).map { $0 != registration.deviceToken } ?? false
            let resendsWatchToken = resendWatchToken && ringingWatchVoIPToken != nil
            guard tokenChanged || resendsWatchToken || registration.preferences != preferences
                    || registration.voipToken != voipToken || registration.watchVoipToken != ringingWatchVoIPToken
                    || locationTokenChange(registered: registration.locationToken) != .keep
                    || Self.resendsRoomInvite(relayCapabilities: relayMeta?.capabilities,
                                              relayKeepsRoomInvite: registration.relayKeepsRoomInvite)
                    || Self.resendsFeedReport(relayCapabilities: relayMeta?.capabilities,
                                              relayKeepsFeedReport: registration.relayKeepsFeedReport)
                    || Self.resendsSound(relayCapabilities: relayMeta?.capabilities,
                                         relayKeepsSound: registration.relayKeepsSound) else { return }
            try await updateRegistration(deviceToken: deviceToken, resendWatchToken: resendsWatchToken)
        }
        registrationUpdate = update
        return update
    }
    private var registrationUpdate: Task<Void, Error>?

    /// The relay takes room invites (0.21+) but its last answer didn't keep
    /// their switch, so it has them off: the preferences go again, once.
    /// A relay meta refresh queues the update.
    nonisolated static func resendsRoomInvite(relayCapabilities: [String]?, relayKeepsRoomInvite: Bool?) -> Bool {
        relayCapabilities?.contains(RoomInvitesClient.capability) == true && relayKeepsRoomInvite != true
    }

    /// Whether a relay's answer to a registration or an update kept the
    /// room invites switch, set either way.
    nonisolated static func relayKeepsRoomInvite(_ data: Data) -> Bool {
        relayKeeps("room_invite", data)
    }

    /// The relay sends feed reports (0.31+, `feed-reports`) but its last
    /// answer didn't keep their switch: the preferences go again, once.
    nonisolated static func resendsFeedReport(relayCapabilities: [String]?, relayKeepsFeedReport: Bool?) -> Bool {
        relayCapabilities?.contains(feedReportsRelayCapability) == true && relayKeepsFeedReport != true
    }

    /// The relay's capability for `feed.report` pushes.
    nonisolated static let feedReportsRelayCapability = "feed-reports"

    nonisolated static func relayKeepsFeedReport(_ data: Data) -> Bool {
        relayKeeps("feed_report", data)
    }

    /// The relay plays picked notification sounds (0.32+,
    /// `notification-sounds`) but its last answer didn't keep the pick: an
    /// installation saved by an older relay, which dropped it. The
    /// preferences go again, once.
    nonisolated static func resendsSound(relayCapabilities: [String]?, relayKeepsSound: Bool?) -> Bool {
        relayCapabilities?.contains(notificationSoundsRelayCapability) == true && relayKeepsSound != true
    }

    /// The relay's capability for `notification_sound`.
    nonisolated static let notificationSoundsRelayCapability = "notification-sounds"

    nonisolated static func relayKeepsSound(_ data: Data) -> Bool {
        relayPreference("notification_sound", data) is String
    }

    private nonisolated static func relayKeeps(_ key: String, _ data: Data) -> Bool {
        relayPreference(key, data) is Bool
    }

    private nonisolated static func relayPreference(_ key: String, _ data: Data) -> Any? {
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let preferences = (body?["installation"] as? [String: Any])?["preferences"] as? [String: Any]
        return preferences?[key]
    }

    /// A "Hermes wants to talk" notification Conduit posted itself (#449).
    /// `opensChatOnly`: a missed call's Open Chat, which opens its chat
    /// without calling back.
    func receiveLocalCallNotification(_ userInfo: [AnyHashable: Any], opensChatOnly: Bool = false) {
        guard let target = HermesCallNotifications.localTarget(from: userInfo, opensChatOnly: opensChatOnly) else { return }
        route(target)
    }

    /// A confirmation or phone change was tapped while an earlier tap on a
    /// call's notification still waited to open (Hermes was out of reach,
    /// and a first open waits however long that takes): the newer tap wins,
    /// so no voice call starts behind its panel once Hermes is back (issue
    /// 5409). Only a tap does: one that merely arrives leaves the call the
    /// user asked for. A call answered on its ring (`isAnswered`) isn't an
    /// old tap, and goes on.
    func standDownWaitingCallTap(isAnswered: (ConduitNotificationTarget) -> Bool) {
        guard let target = pendingTarget, target.call != nil, !isAnswered(target) else { return }
        clearPendingTarget(target)
    }

    /// A guest's notification was tapped after a dashboard's still waiting for Hermes: neither its call,
    /// its chat, its room invite nor its report opens later, over or behind the guest's. A Reply's words go on
    /// to their chat, and so does an answered call.
    func standDownWaitingTap(isAnswered: (ConduitNotificationTarget) -> Bool) {
        pendingRoomInvite = nil
        pendingFeedReport = nil
        guard let target = pendingTarget, target.reply == nil, target.call == nil || !isAnswered(target) else { return }
        clearPendingTarget(target)
    }

    /// A call from Hermes answered with Conduit on screen opens as its
    /// notification's Talk button would (#449).
    func routeAnsweredHermesCall(_ target: ConduitNotificationTarget) {
        route(target)
    }

    /// A chat link for another profile or dashboard
    /// (`conduit://session/<id>?profile=…&dashboard=…`) opens as a
    /// notification for that chat would.
    func routeChatLink(_ target: ConduitNotificationTarget) {
        route(target)
    }

    private func route(_ target: ConduitNotificationTarget) {
        navigationRetryTask?.cancel()
        navigationRetryTask = nil
        replacePendingTarget(with: target)
        pendingRetryCount = 0
        pendingRouteDeadline = now().advanced(by: routeRetryWindow)
        pendingRouteOpenStarted = false
        pendingRouteRetryFiredAt = nil
        pendingRouteAwaitsCall = false
        if pendingPulseQuiet != nil {
            // A retry this tap replaces: its task is waiting for the call,
            // and nothing else would stop it.
            pulseQuietAttempt += 1
        }
        pendingPulseQuiet = nil
        pendingPulseQuietSince = nil
        forgetWaitingPulseQuiet()
        forgetWaitingTap()
        navigationAttempt += 1
    }

    /// Retains the push's relay gateway discriminator for every relay
    /// request id the decision carries, so a later answer echoes it.
    private func retainRelayGatewayID(for target: ConduitNotificationTarget) {
        guard let gatewayID = target.relayGatewayID else { return }
        switch target.decision {
        case .clarify(let requestID, _, _):
            recordRelayGatewayID(gatewayID, forRequestID: requestID)
        case .clarifyBatch(let requestID, _):
            recordRelayGatewayID(gatewayID, forRequestID: requestID)
        case .approval:
            // Approvals answer through the gateway's approval.respond
            // directly; the relay discriminator is never involved.
            break
        case .none:
            // A plain routing push carries no decision at all.
            break
        }
    }

    /// The Inbox widget's tapped report: it opens as a tapped push's does,
    /// once Hermes is connected and the plugin has said what it keeps.
    func openFeedReportFromWidget(_ report: FeedReportTarget) {
        pendingFeedReport = report
    }

    /// The tapped report has opened, or can't: a newer tap stays.
    func clearPendingFeedReport(_ report: FeedReportTarget) {
        guard pendingFeedReport == report else { return }
        pendingFeedReport = nil
    }

    /// The tapped invite has opened, or can't: a newer tap stays.
    func clearPendingRoomInvite(_ invite: RoomInviteTarget) {
        guard pendingRoomInvite == invite else { return }
        pendingRoomInvite = nil
    }

    /// A Reply's words outlive a newer tap: an identical tap carries them
    /// on, any other keeps them for their chat.
    private func replacePendingTarget(with target: ConduitNotificationTarget) {
        if let old = pendingTarget, old != target, old.reply != nil {
            replacedReplies.append(old)
        }
        pendingTarget = target
    }

    func takeReplacedReplies() -> [ConduitNotificationTarget] {
        defer { replacedReplies = [] }
        return replacedReplies
    }

    func clearPendingTarget(_ target: ConduitNotificationTarget) {
        guard pendingTarget == target else { return }
        navigationRetryTask?.cancel()
        navigationRetryTask = nil
        pendingTarget = nil
        pendingRetryCount = 0
        pendingRouteDeadline = nil
        pendingRouteOpenStarted = false
        pendingRouteRetryFiredAt = nil
        pendingRouteAwaitsCall = false
        forgetWaitingTap()
    }

    /// No attempt of the pending tap's route has started yet, or it opens
    /// after a call as if just made: its window, and its failures, are its own.
    var pendingRouteIsFresh: Bool { !pendingRouteOpenStarted || pendingRouteAwaitsCall }

    /// An open of `target` is starting: a retry still waiting would only
    /// cancel it when it fires, so it stands down. Returns false, clearing
    /// the target, when the tap already had an open and its window has run
    /// out: the app went offline mid-open or while a retry was due, and the
    /// reconnect came too late for that tap to open now (#789). A tap's
    /// first open always runs, however slowly the launch connected, and so
    /// does the retry the window's end scheduled, when it starts on time.
    @discardableResult
    func beginNotificationRoute(_ target: ConduitNotificationTarget) -> Bool {
        guard pendingTarget == target else { return true }
        navigationRetryTask?.cancel()
        navigationRetryTask = nil
        let startedAt = now()
        if pendingRouteAwaitsCall {
            // The call it waited for has ended: the tap opens as if just
            // made, with a window of its own.
            pendingRouteAwaitsCall = false
            forgetWaitingTap()
            pendingRetryCount = 0
            pendingRouteDeadline = startedAt.advanced(by: routeRetryWindow)
            pendingRouteRetryFiredAt = nil
            pendingRouteOpenStarted = true
            return true
        }
        let scheduledRetry = pendingRouteRetryFiredAt.map {
            $0.duration(to: startedAt) <= scheduledRetryStartAllowance
        } ?? false
        pendingRouteRetryFiredAt = nil
        if pendingRouteOpenStarted, !scheduledRetry,
           let deadline = pendingRouteDeadline, startedAt >= deadline {
            clearPendingTarget(target)
            return false
        }
        pendingRouteOpenStarted = true
        return true
    }

    /// The route ran while the app is offline: a retry that came due now
    /// has nothing to open, and the reconnect that opens the tap is not it.
    func notificationRouteAwaitsConnection(_ target: ConduitNotificationTarget) {
        guard pendingTarget == target else { return }
        pendingRouteRetryFiredAt = nil
    }

    /// The open stopped for a call it would have ended: the tap stays
    /// pending until the call ends, with no retry or window meanwhile. The
    /// route runs again at once, to wait there for the call to end.
    func notificationRouteAwaitsCall(_ target: ConduitNotificationTarget) {
        guard pendingTarget == target else { return }
        navigationRetryTask?.cancel()
        navigationRetryTask = nil
        pendingRouteRetryFiredAt = nil
        pendingRouteAwaitsCall = true
        keepWaitingTap(target)
        if pendingPulseQuiet != nil {
            // Pressed while this tap's open was still running: the newer
            // waiter owns the call's end, so the two don't both take the
            // screen when it comes, as `pulseQuietAwaitsCall` does the
            // other way round.
            pendingPulseQuiet = nil
            pendingPulseQuietSince = nil
            forgetWaitingPulseQuiet()
            pulseQuietAttempt += 1
        }
        navigationAttempt += 1
    }

    /// Waits until two checks in a row, `interval` apart, find `isReady`
    /// (no call, and Conduit on screen): a call changing hands isn't over,
    /// and a switch waits for the screen. The checks run on a timer since
    /// not every call's end changes state a view observes. False when
    /// cancelled first.
    static func waitForCallToEnd(
        interval: Duration,
        isReady: () -> Bool,
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async -> Bool {
        var readyBefore = false
        while true {
            let ready = isReady()
            if ready, readyBefore { return true }
            readyBefore = ready
            do { try await sleep(interval) } catch { return false }
        }
    }

    private func keepWaitingTap(_ target: ConduitNotificationTarget) {
        guard let keptTaps else { return }
        let tap = WaitingTap(
            profile: target.profile,
            profileName: target.profileName,
            sessionId: target.sessionId,
            durableSessionID: target.durableSessionID,
            dashboardID: target.dashboardID,
            relayGatewayID: target.relayGatewayID,
            type: target.type,
            decision: target.decision,
            roomID: target.roomID,
            reply: target.reply,
            waitingSince: date()
        )
        keptTaps.set(try? JSONEncoder().encode(tap), forKey: Self.waitingTapKey)
    }

    private func forgetWaitingTap() {
        keptTaps?.removeObject(forKey: Self.waitingTapKey)
    }

    /// A tap that was waiting for a call when Conduit closed waits again:
    /// its notification is gone, and closing Conduit ended any call on the
    /// phone, so it opens once Conduit is on screen with no call. Not one
    /// older than `waitingTapLifetime`.
    private func restoreWaitingTap() {
        guard let keptTaps, pendingTarget == nil, let data = keptTaps.data(forKey: Self.waitingTapKey) else { return }
        guard let tap = try? JSONDecoder().decode(WaitingTap.self, from: data),
              (0..<Self.waitingTapLifetime).contains(date().timeIntervalSince(tap.waitingSince)) else {
            forgetWaitingTap()
            return
        }
        var target = ConduitNotificationTarget(
            profile: tap.profile,
            profileName: tap.profileName,
            sessionId: tap.sessionId,
            durableSessionID: tap.durableSessionID,
            dashboardID: tap.dashboardID,
            relayGatewayID: tap.relayGatewayID,
            type: tap.type,
            decision: tap.decision,
            roomID: tap.roomID
        )
        target.reply = tap.reply
        retainRelayGatewayID(for: target)
        replacePendingTarget(with: target)
        pendingRouteAwaitsCall = true
        navigationAttempt += 1
    }

    /// Schedules another open of `target` after one that can still succeed
    /// failed, backing off (1 s, 2 s, 4 s, then every 8 s) until the window
    /// that started at the tap runs out; the failure after that clears the
    /// target. Returns whether a retry is scheduled.
    @discardableResult
    func handleFailedNotificationRoute(_ target: ConduitNotificationTarget) -> Bool {
        guard pendingTarget == target, let deadline = pendingRouteDeadline else {
            clearPendingTarget(target)
            return false
        }
        let failedAt = now()
        guard failedAt < deadline else {
            clearPendingTarget(target)
            return false
        }
        let backoff = min(self.retryDelay * (1 << min(pendingRetryCount, 3)), maxRetryDelay)
        let retryDelay = min(backoff, failedAt.duration(to: deadline))
        // When the retry is due, not when its task wakes: a sleep that ran
        // out while the app was suspended wakes late, and that is a late
        // open like any other.
        let dueAt = failedAt.advanced(by: retryDelay)
        pendingRetryCount += 1
        navigationRetryTask?.cancel()
        navigationRetryTask = Task { [weak self] in
            try? await Task.sleep(for: retryDelay)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.navigationRetryTask = nil
            self.pendingRouteRetryFiredAt = dueAt
            self.navigationAttempt += 1
        }
        return true
    }

    /// Parses the routing payload into a notification target. Static and
    /// internal so the dashboard-identity parsing rules are testable without
    /// the singleton's registration state.
    static func parseNotificationTarget(from userInfo: [AnyHashable: Any]) -> ConduitNotificationTarget? {
        parseNotificationTarget(
            from: userInfo,
            records: e2eKeyStore.records(),
            knownGatewayIDs: NotificationSharedSettings.knownGatewayIDs,
            keysProvisioned: NotificationSharedSettings.keysProvisioned
        )
    }

    /// End-to-end encryption decides what a push may drive (#431): a sealed
    /// push routes only from its verified content and the pairing its key
    /// belongs to; plaintext routes only for pairings that never set up
    /// encryption; anything else routes nowhere.
    static func parseNotificationTarget(
        from userInfo: [AnyHashable: Any],
        records: [E2EKeyRecord],
        knownGatewayIDs: Set<String>,
        keysProvisioned: Bool,
        now: Date = Date()
    ) -> ConduitNotificationTarget? {
        target(
            for: NotificationE2E.evaluate(userInfo, records: records, knownGatewayIDs: knownGatewayIDs, keysProvisioned: keysProvisioned, now: now),
            userInfo: userInfo
        )
    }

    /// The invite a `room.invite` push opens (Linked Rooms), under the same
    /// end-to-end rules as a chat's tap.
    static func parseRoomInviteTarget(
        from userInfo: [AnyHashable: Any],
        records: [E2EKeyRecord],
        knownGatewayIDs: Set<String>,
        keysProvisioned: Bool,
        now: Date = Date()
    ) -> RoomInviteTarget? {
        roomInviteTarget(
            for: NotificationE2E.evaluate(userInfo, records: records, knownGatewayIDs: knownGatewayIDs, keysProvisioned: keysProvisioned, now: now),
            userInfo: userInfo
        )
    }

    private static func roomInviteTarget(for evaluation: NotificationE2E.Evaluation, userInfo: [AnyHashable: Any]) -> RoomInviteTarget? {
        switch evaluation {
        case .legacy:
            // The relay keeps the room in body.conduit, with the top-level
            // copy a routing stub.
            let direct = userInfo["conduit"] as? [String: Any]
            let nested = (userInfo["body"] as? [String: Any])?["conduit"] as? [String: Any]
            return RoomInviteTarget.parse((nested?["room"] is [String: Any] ? nested : direct) ?? [:])
        case .untrusted:
            return nil
        case .verified(let verified):
            return RoomInviteTarget.parse(verified.routingPayload)
        }
    }

    /// The report a `feed.report` push opens, under the same end-to-end
    /// rules as a chat's tap.
    static func parseFeedReportTarget(
        from userInfo: [AnyHashable: Any],
        records: [E2EKeyRecord],
        knownGatewayIDs: Set<String>,
        keysProvisioned: Bool,
        now: Date = Date()
    ) -> FeedReportTarget? {
        feedReportTarget(
            for: NotificationE2E.evaluate(userInfo, records: records, knownGatewayIDs: knownGatewayIDs, keysProvisioned: keysProvisioned, now: now),
            userInfo: userInfo
        )
    }

    private static func feedReportTarget(for evaluation: NotificationE2E.Evaluation, userInfo: [AnyHashable: Any]) -> FeedReportTarget? {
        switch evaluation {
        case .legacy:
            // The relay keeps the feed in body.conduit, as a room invite's room.
            let direct = userInfo["conduit"] as? [String: Any]
            let nested = (userInfo["body"] as? [String: Any])?["conduit"] as? [String: Any]
            return FeedReportTarget.parse((nested?["feed"] is [String: Any] ? nested : direct) ?? [:])
        case .untrusted:
            return nil
        case .verified(let verified):
            return FeedReportTarget.parse(verified.routingPayload)
        }
    }

    /// The relay's routing stub says it's a feed's report.
    nonisolated static func isFeedReportPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        NotificationE2E.routingStub(userInfo)?["type"] as? String == "feed.report"
    }

    /// The relay's routing stub says it's an invite to a room. Whether it
    /// opens anything is `parseRoomInviteTarget`'s call.
    nonisolated static func isRoomInvitePush(_ userInfo: [AnyHashable: Any]) -> Bool {
        NotificationE2E.routingStub(userInfo)?["type"] as? String == "room.invite"
    }

    /// The chat a delivered notification belongs to, to clear it once that
    /// chat is read (#1579): the extension's note on a sealed push, which
    /// outlives the envelope's day, else what the push itself routes to.
    static func readChatTarget(from userInfo: [AnyHashable: Any], records: [E2EKeyRecord]) -> ConduitNotificationTarget? {
        if let note = ReadChatHint.read(userInfo) { return target(from: note) }
        return parseNotificationTarget(
            from: userInfo,
            records: records,
            knownGatewayIDs: NotificationSharedSettings.knownGatewayIDs,
            keysProvisioned: NotificationSharedSettings.keysProvisioned
        )
    }

    private static func target(for evaluation: NotificationE2E.Evaluation, userInfo: [AnyHashable: Any]) -> ConduitNotificationTarget? {
        switch evaluation {
        case .legacy:
            return parsePlaintextNotificationTarget(from: userInfo)
        case .untrusted:
            return nil
        case .verified(let verified):
            return target(from: verified.routingPayload)
        }
    }

    private static func parsePlaintextNotificationTarget(from userInfo: [AnyHashable: Any]) -> ConduitNotificationTarget? {
        // A decision, a call or a group room rides only in body.conduit.
        target(from: NotificationE2E.plaintextRouting(userInfo))
    }

    private static func target(from payload: [String: Any]) -> ConduitNotificationTarget? {
        guard let sessionId = payload["session_id"] as? String,
              !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let durableSessionID = Self.routingDurableSessionID(from: payload)
        let profile = (payload["profile"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileName = (payload["profile_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let type = (payload["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        // The relay stamps `dashboard_id` (an opaque Conduit dashboard UUID)
        // from the authenticated gateway's pairing binding. A malformed value
        // is preserved as its own failure mode: it must fail closed, never
        // degrade to the legacy unscoped route.
        let rawDashboardID = (payload["dashboard_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasMalformedDashboardID: Bool
        let dashboardID: UUID?
        if let rawDashboardID, !rawDashboardID.isEmpty {
            if let uuid = UUID(uuidString: rawDashboardID) {
                dashboardID = uuid
                hasMalformedDashboardID = false
            } else {
                dashboardID = nil
                hasMalformedDashboardID = true
            }
        } else {
            dashboardID = nil
            hasMalformedDashboardID = false
        }
        // The relay gateway discriminator is opaque routing metadata from
        // the authenticated-gateway-stamped payload; retained verbatim.
        let rawRelayGatewayID = (payload["gateway_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ConduitNotificationTarget(
            profile: profile?.isEmpty == false ? profile : nil,
            profileName: profileName?.isEmpty == false ? profileName : nil,
            sessionId: sessionId,
            durableSessionID: durableSessionID,
            dashboardID: dashboardID,
            hasMalformedDashboardID: hasMalformedDashboardID,
            relayGatewayID: rawRelayGatewayID?.isEmpty == false ? rawRelayGatewayID : nil,
            type: type?.isEmpty == false ? type : nil,
            decision: pendingDecision(from: payload),
            call: HermesCallRequest.parse(payload["call"], type: type),
            roomID: ConduitNotificationTarget.roomID(in: payload, type: type?.isEmpty == false ? type : nil)
        )
    }

    /// The durable conversation id a routing payload may explicitly carry
    /// (`stored_session_id`, or the Hermes-native `session_key` spelling).
    /// Only a top-level routing field counts: an approval card's
    /// `decision.session_key` is the answer key for `approval.respond`, not
    /// this conversation's routing identity, and must not be promoted into
    /// one. Older notifier builds send neither field; nil degrades to alias
    /// resolution.
    private static func routingDurableSessionID(from payload: [String: Any]) -> String? {
        for key in ["stored_session_id", "session_key"] {
            guard let value = payload[key] as? String else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// A question's card from a row of the plugin's waiting list, which
    /// carries it as the push did (`decision`, notifier 0.177.17; issue
    /// 2556). Nil for an approval, which its chat's own card answers.
    nonisolated static func waitingQuestionCard(from row: [String: Any]) -> PendingDecisionPayload? {
        switch pendingDecision(from: row) {
        case let card?:
            if case .approval = card { return nil }
            return card
        case nil:
            return nil
        }
    }

    /// Parses the structured decision content the relay forwards alongside a
    /// decision notification (see the background-arrival design doc). Returns
    /// nil for non-decision notifications or malformed/unknown payloads so the
    /// notification degrades to its ordinary routing target. An approval
    /// requires a session key to answer, a description to display, and at
    /// least one usable choice — otherwise a cached card could render the
    /// approval view's default action set, which the payload never promised.
    nonisolated private static func pendingDecision(from payload: [String: Any]) -> PendingDecisionPayload? {
        guard let decision = payload["decision"] as? [String: Any],
              let kind = (decision["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !kind.isEmpty else {
            return nil
        }
        switch kind {
        case "approval":
            guard let sessionKey = (decision["session_key"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !sessionKey.isEmpty,
                let description = (decision["description"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                !description.isEmpty,
                let rawChoices = decision["choices"] as? [Any] else {
                return nil
            }
            let choices = rawChoices
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !choices.isEmpty else { return nil }
            return .approval(sessionKey: sessionKey, description: description, choices: choices)
        case "clarify":
            // The request id must be a plugin-minted `conduit-push-…` id: any
            // other id would be routed to the gateway's clarify.respond, which
            // can never resolve it.
            guard let requestId = (decision["request_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                requestId.hasPrefix(PendingDecisionPayload.relayRequestPrefix),
                requestId.count > PendingDecisionPayload.relayRequestPrefix.count else {
                return nil
            }
            // Batch form (current notifier): questions[] with qids preserved.
            // The parser upholds the same guarantees as the native parser:
            // duplicate qids collapse (first wins) so SwiftUI Identifiable
            // lists and per-question answer targets stay unambiguous.
            if let rawQuestions = decision["questions"] as? [[String: Any]],
               !rawQuestions.isEmpty {
                var questions: [ClarifyQuestion] = []
                var seenQids = Set<String>()
                for entry in rawQuestions {
                    guard let question = Self.pushClarifyQuestion(from: entry),
                          seenQids.insert(question.id).inserted else { continue }
                    questions.append(question)
                }
                if !questions.isEmpty {
                    return .clarifyBatch(requestId: requestId, questions: questions)
                }
                // A questions[] payload where nothing survived falls through
                // to the legacy scalar decoding below.
            }
            guard let question = (decision["question"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !question.isEmpty else {
                return nil
            }
            let choices = ((decision["choices"] as? [Any])?
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }) ?? []
            return .clarify(requestId: requestId, question: question, choices: choices)
        default:
            return nil
        }
    }

    /// One pushed batch question. The plugin relays the gateway's wire entry
    /// (qid/question/choices/multi_select); qids are preserved as identity —
    /// they are NOT synthetic, so per-question relay answers can address
    /// them.
    nonisolated private static func pushClarifyQuestion(from entry: [String: Any]) -> ClarifyQuestion? {
        guard let question = (entry["question"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !question.isEmpty else {
            return nil
        }
        guard let qid = (entry["qid"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !qid.isEmpty else {
            return nil
        }
        let rawChoices = entry["choices"] as? [Any] ?? []
        // Duplicate choice values collapse (first wins) — they would render
        // as duplicate rows and answer ambiguously.
        var seenValues = Set<String>()
        let choices = rawChoices
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seenValues.insert($0).inserted }
            .map { ClarifyChoice(label: $0, value: $0) }
        let multiSelect = (entry["multi_select"] as? Bool) == true && !choices.isEmpty
        return ClarifyQuestion(id: qid, question: question, choices: choices, multiSelect: multiSelect)
    }

    private func requestDeviceToken(timeout: Duration = .seconds(20)) async throws -> String {
        if let deviceToken { return deviceToken }
        // One request at a time: a second would overwrite the pending
        // continuation and leave its caller waiting forever.
        guard tokenContinuation == nil else {
            throw PushNotificationError.tokenRequestPending
        }
        // APNs can stay silent. Without a timeout, callers that hold
        // `isWorking` would keep the notification controls, including the
        // relay field, disabled until relaunch.
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            // No-op if the token already arrived (continuation is nil).
            self?.failTokenRequest(PushNotificationError.tokenTimeout)
        }
        defer { timeoutTask.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            tokenContinuation = continuation
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    private func register(deviceToken: String) async throws {
        if registration != nil {
            try await queueRegistrationUpdate(deviceToken: deviceToken)?.value
            return
        }
        // No registration yet, so `relayURL` is the configured relay.
        let issuer = relayURL
        // The credential it issues could never be used over a transport
        // the policy refuses, so don't register there at all.
        guard RelayTransportPolicy.allowsCredentialTransport(issuer) else {
            throw RelayDecisionError.insecureTransport
        }
        let voipToken = self.voipToken
        let watchToken = ringingWatchVoIPToken
        let locationToken = relayLocationToken
        var body = RegistrationRequest(bundleID: bundleID, deviceToken: deviceToken, environment: "production", preferences: preferences, voipToken: voipToken, watchVoipToken: watchToken, locationToken: locationToken)
        var (data, response) = try await sendRegistrationCreate(jsonRequest(path: "/v1/installations", method: "POST", body: body))
        if Self.requiresTokenProof(response: response, data: data) {
            body.tokenProof = try await proveDeviceToken(deviceToken)
            (data, response) = try await sendRegistrationCreate(jsonRequest(path: "/v1/installations", method: "POST", body: body))
        }
        try validate(response: response, data: data)
        let responseBody = try JSONDecoder().decode(RegistrationResponse.self, from: data)
        registration = StoredRegistration(credential: responseBody.credential, installationID: responseBody.installation.id, preferences: responseBody.installation.preferences ?? preferences, relayURL: issuer.absoluteString, deviceToken: deviceToken)
        // Only a relay that rings (0.9+) keeps it; an older one is asked
        // again at the next update.
        registration?.voipToken = responseBody.installation.voip == true ? voipToken : nil
        // Likewise the Watch's, on a relay that rings it (0.10+).
        registration?.watchVoipToken = responseBody.installation.watchVoip == true ? watchToken : nil
        watchRingsForAnotherIPhone = responseBody.installation.watchVoipElsewhere == true
        // And the location push token, which goes only to a relay that
        // says it sends locates (`location-push`).
        registration?.locationToken = responseBody.installation.location != false ? locationToken : nil
        registration?.relayKeepsRoomInvite = Self.relayKeepsRoomInvite(data)
        registration?.relayKeepsFeedReport = Self.relayKeepsFeedReport(data)
        registration?.relayKeepsSound = Self.relayKeepsSound(data)
        // A relay before 0.32 leaves the sound out of its answer: the pick
        // stays this iPhone's, and goes again once the relay keeps sounds.
        var adopted = registration!.preferences
        adopted.sound = preferences.sound
        preferences = adopted
        persistRegistration()
        // A PushKit token that came while this was on its way goes next
        // (at first launch both arrive together), and so does a newer push
        // token.
        if self.voipToken != voipToken || ringingWatchVoIPToken != watchToken || relayLocationToken != locationToken
            || (self.deviceToken.map { $0 != deviceToken } ?? false) {
            observeTokenUpdate(queueRegistrationUpdate())
        }
    }

    private func updateRegistration(deviceToken: String? = nil, resendWatchToken: Bool = false) async throws {
        guard let registration else { return }
        let voipToken = self.voipToken
        let voipChange: VoIPTokenChange = registration.voipToken == voipToken ? .keep : (voipToken.map(VoIPTokenChange.set) ?? .clear)
        let watchToken = ringingWatchVoIPToken
        let watchChange: VoIPTokenChange = registration.watchVoipToken == watchToken && !resendWatchToken
            ? .keep : (watchToken.map(VoIPTokenChange.set) ?? .clear)
        let locationToken = relayLocationToken
        let locationChange = locationTokenChange(registered: registration.locationToken)
        // What the relay keeps once this lands, rather than whatever the
        // preferences are by then.
        let sentPreferences = preferences
        var body = UpdateRegistrationRequest(deviceToken: deviceToken ?? self.deviceToken, preferences: sentPreferences, voipToken: voipChange, watchVoipToken: watchChange, locationToken: locationChange)
        let path = "/v1/installations/\(registration.installationID)"
        let data: Data
        do {
            var (sent, response) = try await sendRegistrationUpdate(jsonRequest(path: path, method: "PUT", body: body, credential: registration.credential))
            // A new device token needs the same proof as registering it.
            if Self.requiresTokenProof(response: response, data: sent), let token = body.deviceToken {
                body.tokenProof = try await proveDeviceToken(token)
                (sent, response) = try await sendRegistrationUpdate(jsonRequest(path: path, method: "PUT", body: body, credential: registration.credential))
            }
            try validate(response: response, data: sent)
            data = sent
        } catch {
            // Superseded meanwhile: its failure is about an installation
            // that is gone, not one to report.
            guard self.registration?.installationID == registration.installationID else { return }
            throw error
        }
        // The relay moved (or push was turned off) while this was on its
        // way: its answer describes an installation that is gone.
        guard self.registration?.installationID == registration.installationID else { return }
        self.registration?.preferences = sentPreferences
        self.registration?.relayKeepsRoomInvite = Self.relayKeepsRoomInvite(data)
        self.registration?.relayKeepsFeedReport = Self.relayKeepsFeedReport(data)
        self.registration?.relayKeepsSound = Self.relayKeepsSound(data)
        if let token = body.deviceToken {
            self.registration?.deviceToken = token
            if token == self.deviceToken { clearTokenUpdateError() }
        }
        let installation = (try? JSONDecoder().decode(UpdateRegistrationResponse.self, from: data))?.installation
        // Another update sent a newer token meanwhile, and this one may
        // have landed after it: the newer token goes again, last.
        var newerToken = false
        if voipChange != .keep {
            let rings = installation?.voip == true
            self.registration?.voipToken = rings ? voipToken : nil
            newerToken = rings && voipToken != self.voipToken
        }
        if watchChange != .keep {
            let rings = installation?.watchVoip == true
            self.registration?.watchVoipToken = rings ? watchToken : nil
            newerToken = newerToken || (rings && watchToken != ringingWatchVoIPToken)
        } else if registration.watchVoipToken != nil, installation?.watchVoip == false {
            // The relay let it go (the pairing moved to another iPhone): the
            // next update sends it again, so a Watch back with this iPhone
            // rings here again. While the other iPhone holds it, the relay
            // leaves it out and says so (watchRingsForAnotherIPhone).
            self.registration?.watchVoipToken = nil
        }
        if let installation { watchRingsForAnotherIPhone = installation.watchVoipElsewhere == true }
        if locationChange != .keep {
            let locates = installation?.location != false
            self.registration?.locationToken = locates ? locationToken : nil
            newerToken = newerToken || (locates && locationToken != relayLocationToken)
        }
        persistRegistration()
        // A switch flipped meanwhile goes next, if no update queued since
        // has sent it already.
        if newerToken || preferences != sentPreferences { queueRegistrationUpdate() }
    }

    private func jsonRequest<Body: Encodable>(path: String, method: String, body: Body, credential: String? = nil) throws -> URLRequest {
        let url = relayURL.appending(path: path)
        // A request carrying the pairing credential enforces the transport
        // policy (HTTPS, or loopback HTTP for self-hosted development).
        if credential != nil, !RelayTransportPolicy.allowsCredentialTransport(url) {
            throw RelayDecisionError.insecureTransport
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let credential {
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw PushNotificationError.relay(Self.relayErrorMessage(data: data))
        }
    }

    /// What a relay refusal means, from its `{"error": "<code>"}` body
    /// (relay/src/server.mjs): a known code as a sentence, another code
    /// named, and a `message` (no relay sends one today) as it is.
    nonisolated static func relayErrorMessage(data: Data) -> String {
        let body = try? JSONDecoder().decode(RelayErrorBody.self, from: data)
        switch body?.error {
        case "unauthorized":
            return AppLocalization.string("The push relay no longer knows this iPhone. Turn notifications off and on again in Settings > Notifications.", table: .notifications)
        case "invalid_topic", "production_only":
            return AppLocalization.string("The push relay can't send to this build of Conduit. Check the relay's APNs settings.", table: .notifications)
        case "invalid_device_token", "token_proof_required", "token_proof_invalid":
            return AppLocalization.string("The push relay couldn't confirm this iPhone's push token. Try again.", table: .notifications)
        case "installation_limit_reached", "gateway_limit_reached":
            return AppLocalization.string("The push relay has no room for this iPhone. Ask whoever runs it to make room.", table: .notifications)
        case "rate_limited":
            return AppLocalization.string("The push relay is busy. Try again in a minute.", table: .notifications)
        case "answer_too_large":
            return RelayDecisionError.answerTooLarge.errorDescription ?? ""
        case let code? where !code.isEmpty:
            return AppLocalization.string("Push relay request failed (\(code)).", table: .notifications)
        default:
            if let message = body?.message, !message.isEmpty { return message }
            return AppLocalization.string("Push relay request failed.", table: .notifications)
        }
    }

    private func persistRegistration() {
        guard let registration, let data = try? JSONEncoder().encode(registration) else { return }
        KeychainHelper.savePushRegistration(data)
    }
}

private struct LiveActivityRegistration: Encodable {
    let pushToken: String
    let sessionIDs: [String]
    let startedAgo: TimeInterval

    enum CodingKeys: String, CodingKey {
        case pushToken = "push_token"
        case sessionIDs = "session_ids"
        case startedAgo = "started_ago"
    }
}

private struct LiveActivityStartToken: Encodable {
    let pushToken: String?
    let language: String?

    enum CodingKeys: String, CodingKey {
        case pushToken = "push_token"
        case language
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(pushToken, forKey: .pushToken)
        try container.encodeIfPresent(language, forKey: .language)
    }
}

private struct LiveActivityRemoval: Encodable {
    let pushToken: String

    enum CodingKeys: String, CodingKey {
        case pushToken = "push_token"
    }
}

private struct StoredRegistration: Codable {
    let credential: String
    let installationID: String
    var preferences: ConduitNotificationPreferences
    /// The relay that issued `credential`. Optional so registrations saved
    /// before it was recorded still decode.
    var relayURL: String?
    /// The APNs token the relay last accepted. Nil for registrations saved
    /// before it was recorded.
    var deviceToken: String? = nil
    /// The PushKit token the relay rings (#449); nil when it has none.
    var voipToken: String? = nil
    /// The Apple Watch's PushKit token the relay rings too.
    var watchVoipToken: String? = nil
    /// The location push token the relay sends locates to.
    var locationToken: String? = nil
    /// The relay's last answer kept the room invites switch: a relay before
    /// 0.21 drops the key, and one registered before Conduit showed invites
    /// has never had it. Nil for registrations saved before it was recorded.
    var relayKeepsRoomInvite: Bool? = nil
    /// The same for the feed reports switch (relay 0.31+).
    var relayKeepsFeedReport: Bool? = nil
    /// The same for the notification sound (relay 0.32+).
    var relayKeepsSound: Bool? = nil
}

private struct RegistrationRequest: Encodable {
    let bundleID: String
    let deviceToken: String
    let environment: String
    let preferences: ConduitNotificationPreferences
    var voipToken: String? = nil
    var watchVoipToken: String? = nil
    var locationToken: String? = nil
    /// The relay's pushed nonce, once it asked for one.
    var tokenProof: String? = nil
    enum CodingKeys: String, CodingKey {
        case bundleID = "bundle_id", deviceToken = "device_token", environment, preferences, voipToken = "voip_token"
        case watchVoipToken = "watch_voip_token", locationToken = "location_token", tokenProof = "token_proof"
    }
}

private struct TokenChallengeRequest: Encodable {
    let bundleID: String
    let deviceToken: String
    let environment: String
    enum CodingKeys: String, CodingKey { case bundleID = "bundle_id", deviceToken = "device_token", environment }
}

/// What an update does to the relay's PushKit token.
enum VoIPTokenChange: Equatable {
    case keep
    case clear
    case set(String)
}

struct UpdateRegistrationRequest: Encodable {
    let deviceToken: String?
    let preferences: ConduitNotificationPreferences
    var voipToken: VoIPTokenChange = .keep
    var watchVoipToken: VoIPTokenChange = .keep
    var locationToken: VoIPTokenChange = .keep
    /// The relay's pushed nonce, when the device token changed.
    var tokenProof: String? = nil
    enum CodingKeys: String, CodingKey {
        case deviceToken = "device_token", preferences, voipToken = "voip_token", watchVoipToken = "watch_voip_token"
        case locationToken = "location_token", tokenProof = "token_proof"
    }

    /// A token is left out to keep it, null to clear it.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(deviceToken, forKey: .deviceToken)
        try container.encodeIfPresent(tokenProof, forKey: .tokenProof)
        try container.encode(preferences, forKey: .preferences)
        for (change, key) in [(voipToken, CodingKeys.voipToken), (watchVoipToken, CodingKeys.watchVoipToken), (locationToken, CodingKeys.locationToken)] {
            switch change {
            case .keep: break
            case .clear: try container.encodeNil(forKey: key)
            case .set(let token): try container.encode(token, forKey: key)
            }
        }
    }
}

private struct RegistrationResponse: Decodable {
    struct Installation: Decodable {
        let id: String
        let preferences: ConduitNotificationPreferences?
        let voip: Bool?
        let watchVoip: Bool?
        let watchVoipElsewhere: Bool?
        let location: Bool?
        enum CodingKeys: String, CodingKey {
            case id, preferences, voip, watchVoip = "watch_voip", watchVoipElsewhere = "watch_voip_elsewhere", location
        }
    }
    let credential: String
    let installation: Installation
}

private struct UpdateRegistrationResponse: Decodable {
    struct Installation: Decodable {
        let voip: Bool?
        let watchVoip: Bool?
        let watchVoipElsewhere: Bool?
        let location: Bool?
        enum CodingKeys: String, CodingKey { case voip, watchVoip = "watch_voip", watchVoipElsewhere = "watch_voip_elsewhere", location }
    }
    let installation: Installation?
}

private struct PairingCreateRequest: Encodable {
    let dashboardID: String
    enum CodingKeys: String, CodingKey { case dashboardID = "dashboard_id" }
}

private struct PairingResponse: Decodable {
    let pairingCode: String
    let expiresAt: String?
    enum CodingKeys: String, CodingKey { case pairingCode = "pairing_code", expiresAt = "expires_at" }
}

/// A relay refusal: `error` is its code; `message` only as a fallback.
private struct RelayErrorBody: Decodable {
    let error: String?
    let message: String?
}

enum PushNotificationError: LocalizedError {
    case permissionDenied
    case tokenTimeout
    case tokenRequestPending
    case tokenProofTimeout
    case relay(String)
    var errorDescription: String? {
        switch self {
        case .permissionDenied: return AppLocalization.string("Allow notifications in Settings to continue.", table: .notifications)
        case .tokenTimeout: return AppLocalization.string("Apple didn't return a push token in time. Check your connection and try again.", table: .notifications)
        case .tokenRequestPending: return AppLocalization.string("Still waiting for a push token from Apple. Try again in a moment.", table: .notifications)
        case .tokenProofTimeout: return AppLocalization.string("The push relay's check didn't reach this iPhone in time. Check your connection and try again.", table: .notifications)
        case .relay(let message): return message
        }
    }
}
