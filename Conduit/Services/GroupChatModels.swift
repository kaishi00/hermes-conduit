import CryptoKit
import Foundation

/// Wire models for the hosted Group Chat JSON-RPC contract
/// (`tui_gateway/methods_groups.py`; shapes from
/// `tui_gateway/contracts/groups_bot_relay.py` / `gateway/hosted_rooms.py`,
/// pinned upstream SHA fdec926e, protocol version 2).
///
/// Decoding is defensive by contract: unknown event kinds decode to their
/// raw string and render generically; malformed identity fields stay raw
/// instead of being silently attributed to another member; the raw payload
/// survives for diagnostics. A decode failure must never crash the app or
/// fabricate room state.
enum GroupWire {
    /// `groups.capabilities.protocol_version` this client was built against.
    /// Negotiation is by METHOD LIST, not by this constant: a gateway
    /// reporting a newer protocol still works for the methods it advertises.
    static let protocolVersion = 2

    /// The methods the foundation slice needs. Each feature checks its own
    /// method before surfacing UI; a gateway advertising none of these has
    /// no Group Chat.
    static let requiredMethods: Set<String> = [
        "groups.list", "groups.create", "groups.state", "groups.send", "groups.log", "groups.disband",
    ]

    /// Methods this slice degrades without (stop surfaces only when present).
    static let optionalMethods: Set<String> = [
        "groups.stop", "groups.rename", "groups.approve", "groups.retry", "groups.context", "groups.continue",
    ]
}

/// The `groups.capabilities` result, reduced to what the client consumes.
struct GroupCapabilities: Equatable {
    let protocolVersion: Int
    /// The gateway runs the hosted-room worker: same-gateway rooms execute
    /// their own rounds server-side and keep running without this client.
    let driverReady: Bool
    let authorityGatewayID: String
    let features: [String]
    let methods: Set<String>
    let maxLogLimit: Int
    /// The profiles this gateway can seat in a room (`seatable_profiles`),
    /// for adding a bot to one (issue 4704). Nil when the host doesn't say.
    var seatableProfiles: [String]? = nil

    func supports(_ method: String) -> Bool { methods.contains(method) }
    var foundationSupported: Bool { GroupWire.requiredMethods.isSubset(of: methods) }
}

enum GroupCapabilitiesDecoder {
    /// Nil when the payload is not a capabilities envelope — callers treat
    /// that as a protocol failure, never as "no groups".
    static func decode(_ result: AnyCodable?) -> GroupCapabilities? {
        guard let object = result?.objectValue else { return nil }
        let methods = Set((object["methods"]?.arrayValue ?? []).compactMap { $0.stringValue })
        guard !methods.isEmpty else { return nil }
        return GroupCapabilities(
            protocolVersion: HermesClient.exactIntValue(object["protocol_version"]) ?? 0,
            driverReady: object["driver"]?.boolValue ?? false,
            authorityGatewayID: object["authority_gateway_id"]?.stringValue ?? "",
            features: (object["features"]?.arrayValue ?? []).compactMap { $0.stringValue },
            methods: methods,
            maxLogLimit: HermesClient.exactIntValue(object["max_log_limit"]) ?? 500,
            seatableProfiles: object["seatable_profiles"]?.arrayValue.map { $0.compactMap { $0.stringValue } }
        )
    }
}

/// One room member. `RoomMember` is an OPEN set upstream (legacy rooms may
/// carry pre-normalization rows), so unknown fields are preserved in
/// `extra` — never dropped, never used for identity.
struct GroupMember: Equatable, Codable {
    let memberID: String?
    let profile: String?
    let handle: String?
    let displayName: String?
    /// Routing metadata (`{kind: local|peer, …}`), preserved verbatim so
    /// cross-gateway parity needs no model migration.
    let target: [String: AnyCodable]?
    let extra: [String: AnyCodable]
    /// `previous_names` when the gateway supplies them — renamed members'
    /// old tags keep styling as mentions (presentation gap-fill only).
    var previousNames: [String] = []
    /// Whose agent it is, for a member on another Hermes: the name your
    /// Link gives its owner (Linked Rooms, `GET /rooms/people` or a room
    /// copy's members). Nil for your own and when no Link names them.
    var owner: String? = nil
    /// Yours, though the room lists it as on another Hermes: an agent of
    /// yours that left a room someone else hosts (`GET /rooms/people`).
    var isYours = false
    /// How it's out of a room over Links: left, or taken out.
    var out: RoomMemberOut? = nil
    /// Taken out of the room it's read in (`room.members_changed`): it
    /// keeps its name and picture on what it said before, but isn't one the
    /// room can be addressed to (issue 4704).
    var isFormer = false
    /// Whether the room can be addressed to it, so a Mention or a Reply to
    /// it is offered: not taken out, and not out of the room over Links
    /// (GroupRoomRecipients.pickable leaves those out; a former member
    /// isn't on the roster it picks from).
    var isAddressable: Bool { out == nil && !isFormer }

    /// What a kept room list saves: everything but `isFormer`, which the
    /// room's replay works out again, so a list saved before it decodes.
    private enum CodingKeys: String, CodingKey {
        case memberID, profile, handle, displayName, target, extra, previousNames, owner, isYours, out
    }

    /// A member on another installation (target kind `peer`): its turns run
    /// on someone else's Hermes, over the room's link.
    var isPeer: Bool { target?["kind"]?.stringValue == "peer" }

    /// The row `groups.members.update` takes back for a member kept in the
    /// room: exactly the fields the host's roster holds, nothing this app
    /// added (issue 4704). Nil for a member without an id, profile and handle.
    var rosterRow: [String: Any]? {
        guard let memberID, !memberID.isEmpty, let profile, !profile.isEmpty, let handle, !handle.isEmpty else { return nil }
        var row: [String: Any] = ["member_id": memberID, "profile": profile, "handle": handle]
        if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { row["display_name"] = name }
        if let target { row["target"] = target.mapValues(\.anyValue) }
        return row
    }

    /// Stable display identity: the member id when present, else the
    /// profile, else the handle. Display names are NEVER identity — two
    /// members may share one, and a rename must not re-route history.
    var identityKey: String {
        for candidate in [memberID, profile, handle] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trimmed.isEmpty { return trimmed }
        }
        return ""
    }
}

/// One room-log actor. `kind` ∈ user|member|gateway|system upstream; an
/// unknown kind is kept verbatim and renders as a neutral system row.
struct GroupActor: Equatable, Codable {
    let kind: String
    let id: String
    let profile: String?
    let displayName: String?
    let connectionID: String?

    /// The member display label for transcript rendering. Identity-matched
    /// on `id`/`profile` only — a bare `display_name` never alone decides
    /// who spoke.
    func displayLabel(members: [GroupMember]) -> String {
        let idKey = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == "member", !idKey.isEmpty {
            if let member = members.first(where: {
                $0.memberID?.caseInsensitiveCompare(idKey) == .orderedSame
                    || $0.profile?.caseInsensitiveCompare(idKey) == .orderedSame
            }) {
                let name = member.displayName ?? member.handle ?? member.profile ?? member.memberID
                if let name, !name.isEmpty { return name }
            }
        }
        if let profile, !profile.isEmpty, kind == "member" { return profile }
        return displayName ?? ""
    }
}

/// One room-log event. `kind` is kept RAW: the gateway appends kinds this
/// client may predate (`turn.started`, `room.members_changed`, future
/// kinds), and an unknown kind is a generic row, never a crash.
struct GroupEvent: Equatable, Identifiable, Codable {
    let roomID: String
    let seq: Int
    let eventID: String
    let kind: String
    let actor: GroupActor
    let authorityEpoch: Int?
    let payload: [String: AnyCodable]
    let createdAt: Double
    /// In a copy of a room someone else hosts, a message its home posted
    /// for one of the room's people (RoomPosts.swift).
    var post: GroupEventPost? = nil

    var id: String { eventID.isEmpty ? "seq-\(seq)" : eventID }

    var isUserMessage: Bool { kind == "message.user" }
    /// A scheduled job's post (Hermes' delivery into a room for cron jobs,
    /// a `cron:` or `cron-notice:` actor): automated, never the user's words.
    var isScheduledPost: Bool {
        isUserMessage && actor.kind == "user"
            && (actor.id.hasPrefix("cron:") || actor.id.hasPrefix("cron-notice:"))
    }

    /// A bot's work update posted back into the room it was started from
    /// (the notifier's room_work, job ids `conduit-work-…`): its "- " lines,
    /// without the note to the bot around them; nil for any other post.
    var workUpdateText: String? {
        guard isScheduledPost, actor.id.hasPrefix("cron:conduit-work-") else { return nil }
        let lines = (messageText ?? "").components(separatedBy: "\n")
            .filter { $0.hasPrefix("- ") }
            .map { String($0.dropFirst(2)) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n\n")
    }
    var isMemberMessage: Bool { kind == "message.member" }
    var isChatMessage: Bool { isUserMessage || isMemberMessage }

    /// The message text of a chat-message event (payload key `text`).
    var messageText: String? {
        guard isChatMessage else { return nil }
        return payload["text"]?.stringValue
    }

    /// The thread a chat/turn event belongs to (`thread_id` payload key).
    var threadID: String? { payload["thread_id"]?.stringValue }

    /// The files a user message carries as Hermes' own room attachments
    /// (`payload.attachments`, Hermes 0.22.6+): Conduit's and Desktop's.
    var attachments: [GroupRoomAttachment] {
        guard isUserMessage else { return [] }
        return (payload["attachments"]?.arrayValue ?? []).compactMap(GroupRoomAttachment.init(wire:))
    }
}

/// A file Hermes keeps for a room message (`groups.attachment.upload`,
/// named in `groups.send`'s manifest, read with `groups.attachment.download`).
/// Hermes hands its pictures to each bot as a chat's are, so a bot without
/// vision reads them through the auxiliary vision model.
struct GroupRoomAttachment: Equatable, Hashable {
    let attachmentID: String
    /// `image`, `pdf` or `file`.
    let kind: String
    let name: String
    let size: Int
    let mime: String

    init(attachmentID: String, kind: String, name: String, size: Int, mime: String) {
        self.attachmentID = attachmentID
        self.kind = kind
        self.name = name
        self.size = size
        self.mime = mime
    }

    init?(wire value: AnyCodable) {
        guard let object = value.objectValue,
              let id = object["attachment_id"]?.stringValue, !id.isEmpty,
              let kind = object["kind"]?.stringValue,
              let name = object["name"]?.stringValue,
              let size = HermesClient.exactIntValue(object["size"]),
              let mime = object["mime"]?.stringValue else { return nil }
        self.init(attachmentID: id, kind: kind, name: name, size: size, mime: mime)
    }

    /// Its line in `groups.send`'s manifest: exactly the fields Hermes takes.
    var manifest: [String: Any] {
        ["attachment_id": attachmentID, "kind": kind, "name": name, "size": size, "mime": mime]
    }

    /// Hermes' limits (gateway/hosted_room_attachments.py).
    static let maxPerMessage = 8
    static let maxBytes = 15_000_000
    static let maxMessageBytes = 25_000_000

    /// Where the room's rows find it: a path of its own under the room, so
    /// it reads through the room's resolver and keeps on the phone as a
    /// chat's pictures do.
    static let pathPrefix = "/conduit-room-attachments/"

    func path(roomID: String) -> String {
        Self.pathPrefix + roomID + "/" + attachmentID + "/" + name
    }

    /// The room and attachment a path names, or nil for any other path.
    static func parse(path: String) -> (roomID: String, attachmentID: String)? {
        guard path.hasPrefix(pathPrefix) else { return nil }
        let parts = path.dropFirst(pathPrefix.count).split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return (String(parts[0]), String(parts[1]))
    }

    /// As the room's rows draw it.
    func attachment(roomID: String) -> Attachment {
        Attachment(
            id: attachmentID,
            name: name,
            uri: path(roomID: roomID),
            mimeType: mime,
            kind: kind == "image" ? .image : .document
        )
    }
}

/// Who a room's home posted a message for: a person by the name its Link
/// gives them, or nil for the copy's own person.
struct GroupEventPost: Equatable, Codable {
    let by: String?
}

/// A hosted room, as `groups.list`/`groups.state` return it. Codable for
/// the copy the Bots list keeps to open on.
struct GroupRoom: Equatable, Identifiable, Codable {
    let roomID: String
    let name: String
    let members: [GroupMember]
    let authorityGatewayID: String
    let authorityEpoch: Int
    let revision: Int
    let createdAt: Double
    let updatedAt: Double
    /// Non-nil once tombstoned; a disbanded room never reopens.
    let disbandedAt: Double?
    /// The replay horizon: the highest seq the room log ever assigned.
    let latestSeq: Int?

    var id: String { roomID }
    var isDisbanded: Bool { disbandedAt != nil }
    /// A room over Links: another person's agent is in it (Linked Rooms).
    var isLinked: Bool { members.contains(where: \.isPeer) }
}

/// What the Bots list keeps of its hosted rooms to open on (#1533): the
/// rooms `groups.list` gave, and the pictures the host keeps for them.
struct KeptGroupRooms: Codable, Equatable {
    struct Picture: Codable, Equatable {
        let roomID: String
        let revision: String
        let data: Data
    }

    var rooms: [GroupRoom]
    var pictures: [Picture]
}

/// What the phone keeps of an open room's log, so the room opens on it
/// while Hermes can't be reached: its newest events, as they stood then.
struct KeptGroupRoomLog: Codable, Equatable {
    let replay: GroupRoomReplay
    let savedAt: Date
}

/// `HostedRoomService.status(room_id)` — the live driver view. Unknown
/// `pending_actions` rows are preserved raw for the next parity slice.
struct GroupDriverStatus: Equatable {
    let running: Bool
    let working: Bool
    /// The driver is blocked on something the room owes it (approval or
    /// clarify pending) — the presentation-level "needs you" signal.
    let blocked: Bool
    let counts: [String: Int]
    let pendingActions: [[String: AnyCodable]]
    /// How the home last found each peer member's route. Hermes keeps these
    /// in memory, so a member not tried since the room service started has
    /// none.
    var peerRoutes: [GroupPeerRoute] = []
    /// The room's live member turns in admission order, from gateways that
    /// report them; nil leaves who's live to the log.
    var memberActivity: [GroupMemberActivity]? = nil

    /// The approvals members are waiting on, in the gateway's order. A row
    /// missing any part of its identity is skipped: `groups.approve` must
    /// name the exact request, or the gateway refuses it.
    var pendingApprovals: [GroupPendingApproval] {
        pendingActions.compactMap(GroupPendingApproval.init(action:))
    }

    /// The route to a member on another Hermes, as the home last found it;
    /// nil for your own agents and for a route not tried yet.
    func routeStatus(for member: GroupMember) -> GroupPeerRoute.Status? {
        guard member.isPeer else { return nil }
        return peerRoutes.last(where: { Self.names($0.memberID, member) })?.status
    }

    /// What a live member's row and the header say about it: a member on
    /// another Hermes reads as cut off or unreachable while its route says
    /// so, unless its turn is running. A turn names its member as
    /// `GroupRoomTurns.liveMember` reads it, among the room's `members`.
    func responderState(for member: GroupMember, in members: [GroupMember]) -> GroupResponderState {
        let seated = members.contains(member) ? members : members + [member]
        if memberActivity?.contains(where: {
            $0.isWorking && GroupRoomTurns.member(withID: $0.memberID, in: seated) == member
        }) == true {
            return .responding
        }
        switch routeStatus(for: member) {
        case .cutOff: return .cutOff
        case .unreachable: return .unreachable
        case .ready, .other, nil: return .responding
        }
    }

    /// The gateway names peer routes by member id.
    private static func names(_ id: String, _ member: GroupMember) -> Bool {
        id.caseInsensitiveCompare(member.identityKey) == .orderedSame
    }

    /// How many times one discussion paused at its cap may be continued
    /// (`max_continues`, Hermes 0.23); nil on a host without Continue.
    var maxContinues: Int? = nil
    /// Who-answers modes the host offers (`routing_modes`: `everyone`,
    /// `lead`, `auto`); nil on a host that routes every message to everyone.
    var routingModes: [String]? = nil
    /// The room's settings, which `groups.state` answers beside the driver
    /// status (`context`); nil when the host didn't send them.
    var roomContext: GroupRoomContext? = nil
    /// The room's round limit (`max_rounds`), where the host's config can
    /// change it; nil means the default.
    var maxRounds: Int? = nil

    /// The same status with the driver's own fields changed, keeping what
    /// the host said about the room.
    func with(running: Bool, working: Bool) -> GroupDriverStatus {
        var status = GroupDriverStatus(
            running: running, working: working, blocked: blocked, counts: counts, pendingActions: pendingActions
        )
        status.maxContinues = maxContinues
        status.routingModes = routingModes
        status.roomContext = roomContext
        status.peerRoutes = peerRoutes
        status.memberActivity = memberActivity
        status.maxRounds = maxRounds
        return status
    }
}

/// One `peer_routes` row of `groups.state`'s driver status
/// (tui_gateway/hosted_room_service.py `_route_statuses`).
struct GroupPeerRoute: Equatable {
    enum Status: Equatable {
        case ready
        /// `needs_reauthorization`: the member's Hermes refused the room's
        /// grant, revoked or run out, until the link is saved again.
        case cutOff
        /// `unavailable`: its Hermes couldn't be reached, or didn't admit
        /// the turn; Hermes tries again.
        case unreachable
        case other(String)

        init(wire: String) {
            switch wire {
            case "ready": self = .ready
            case "needs_reauthorization": self = .cutOff
            case "unavailable": self = .unreachable
            default: self = .other(wire)
            }
        }
    }

    let memberID: String
    let status: Status
}

/// One live turn in `member_activity`: whose it is, where it stands
/// (`queued`, `running`, `stopping`) and the thread it answers in.
struct GroupMemberActivity: Equatable {
    let memberID: String
    let status: String
    let threadID: String?

    init?(object: [String: AnyCodable]) {
        guard let memberID = object["member_id"]?.stringValue, !memberID.isEmpty else { return nil }
        self.memberID = memberID
        status = object["status"]?.stringValue ?? ""
        threadID = object["thread_id"]?.stringValue
    }

    init(memberID: String, status: String, threadID: String? = nil) {
        self.memberID = memberID
        self.status = status
        self.threadID = threadID
    }

    /// The member's turn has the room (Hermes Desktop ranks it over queued).
    var isWorking: Bool { status == "running" || status == "stopping" }
    var isQueued: Bool { status == "queued" }
}

/// How a live member stands, for its row and the header.
enum GroupResponderState: Equatable {
    case responding
    case cutOff
    case unreachable
}

/// One member's status on its pill under a room's title
/// (`GroupRoomTurns.memberStatuses`).
enum GroupMemberStatus: Equatable {
    case needsApproval
    case responding
    case waiting
    case replied
    case passed
    case failed
    case stopped
    case unavailable

    /// The words after the member's name, with the dot between them
    /// (keys apart from the plain words, which mean other things elsewhere).
    var label: String {
        switch self {
        case .needsApproval: return AppLocalization.string("· needs approval", table: .rooms)
        case .responding: return AppLocalization.string("· responding…", table: .rooms)
        case .waiting: return AppLocalization.string("· waiting", table: .rooms)
        case .replied: return AppLocalization.string("· replied", table: .rooms)
        case .passed: return AppLocalization.string("· passed", table: .rooms)
        case .failed: return AppLocalization.string("· failed", table: .rooms)
        case .stopped: return AppLocalization.string("· stopped", table: .rooms)
        case .unavailable: return AppLocalization.string("· unavailable", table: .rooms)
        }
    }

    /// For VoiceOver, without the dot.
    var spoken: String {
        label.trimmingCharacters(in: CharacterSet(charactersIn: "· ").union(.whitespaces))
    }
}

/// Who takes a message that names nobody (`room.context_set` `routing`,
/// `gateway/hosted_room_context.py`). An @mention, @all/@everyone, a reply
/// in a thread and a scheduled post go where they always did.
enum GroupRouting: String, CaseIterable, Equatable {
    /// Every member gets a turn (the default).
    case everyone
    /// The lead picks who takes it (`gateway/hosted_room_lead.py`).
    case lead
    /// One quick model call picks who it is for (`gateway/hosted_room_router.py`).
    case auto
}

/// Which replies in a room this Hermes hosts push: every member's, or only
/// its lead's (the plugin's room_pushes.py).
enum RoomLeadPushes {
    static let capability = "room-lead-pushes"
    static let path = "/api/plugins/conduit_push/rooms/pushes"
}

/// One room's settings: purpose, shared notes and who answers. They live in
/// the room log as `room.context_set` events, and `groups.state` answers
/// the latest.
struct GroupRoomContext: Equatable {
    static let maxPurposeCharacters = 500
    static let maxNotesBytes = 4 * 1024

    var purpose: String = ""
    var notes: String = ""
    var routing: GroupRouting = .everyone
    /// The lead's member id; empty unless `routing` is `lead`.
    var leadMemberID: String = ""
    /// A routing mode this client predates, as the host named it; empty for
    /// the modes above. `routing` reads `everyone` meanwhile, and nothing
    /// here mirrors it.
    var newerRouting: String = ""

    /// From `groups.state`'s `context` or a `room.context_set` payload.
    init(object: [String: AnyCodable]) {
        purpose = object["purpose"]?.stringValue ?? ""
        notes = object["notes"]?.stringValue ?? ""
        let raw = object["routing"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        routing = GroupRouting(rawValue: raw) ?? .everyone
        newerRouting = raw.isEmpty || GroupRouting(rawValue: raw) != nil ? "" : raw
        leadMemberID = routing == .lead ? (object["lead_member_id"]?.stringValue ?? "") : ""
    }

    init(purpose: String = "", notes: String = "", routing: GroupRouting = .everyone, leadMemberID: String = "") {
        self.purpose = purpose
        self.notes = notes
        self.routing = routing
        self.leadMemberID = routing == .lead ? leadMemberID : ""
    }
}

/// One `kind: "approval"` row of `pending_actions`: a member's tool call the
/// hosted driver is holding until someone answers it with `groups.approve`
/// (`tui_gateway/hosted_room_driver.py` `_report_pending_action`). A room
/// member's session has no attached client, so no `approval` server request
/// ever reaches Conduit for it; this row is the only way to see it.
struct GroupPendingApproval: Equatable, Identifiable {
    let memberID: String
    let taskID: String
    let executionGeneration: Int
    let requestID: String
    let command: String
    let description: String
    /// Rooms answer `once` or `deny` only (`GroupsApproveParams.choice`).
    let choices: [String]

    var id: String { "\(memberID)|\(taskID)|\(executionGeneration)|\(requestID)" }

    func allows(_ choice: String) -> Bool { choices.contains(choice) }

    init?(action: [String: AnyCodable]) {
        guard action["kind"]?.stringValue == "approval",
              let memberID = action["member_id"]?.stringValue, !memberID.isEmpty,
              let taskID = action["task_id"]?.stringValue, !taskID.isEmpty,
              let generation = HermesClient.exactIntValue(action["execution_generation"])
        else { return nil }
        let approval = action["approval"]?.objectValue ?? [:]
        // The driver copies the queue id to the row; the approval keeps its own.
        guard let requestID = action["request_id"]?.stringValue ?? approval["request_id"]?.stringValue,
              !requestID.isEmpty
        else { return nil }
        self.memberID = memberID
        self.taskID = taskID
        self.executionGeneration = generation
        self.requestID = requestID
        self.command = approval["command"]?.stringValue ?? ""
        self.description = approval["description"]?.stringValue ?? ""
        let offered = (approval["choices"]?.arrayValue ?? [])
            .compactMap(\.stringValue)
            .filter { $0 == "once" || $0 == "deny" }
        self.choices = offered.isEmpty ? ["once", "deny"] : offered
    }
}

/// One `groups.log` page.
struct GroupLogPage: Equatable {
    let events: [GroupEvent]
    /// The server-provided resume cursor (diagnostics; the replay engine
    /// advances its own cursor only over accepted events).
    let cursor: Int
    let latestSeq: Int
    let hasMore: Bool
    let authorityGatewayID: String
    let authorityEpoch: Int
}

/// `groups.send` result.
struct GroupSendResult: Equatable {
    let event: GroupEvent
    let accepted: Bool
    let driverStarted: Bool
}

// MARK: - Decoders

/// Field-by-field decoders. A room or event row missing its identity decodes
/// to nil and is DROPPED at listing level (a listing tolerates one bad row);
/// identity fields that ARE present are never rewritten, so an actor is
/// never silently conflated with another member.
enum GroupDecoders {
    static func member(_ value: AnyCodable?) -> GroupMember? {
        guard let object = value?.objectValue else { return nil }
        let knownKeys: Set<String> = ["member_id", "profile", "handle", "display_name", "target", "previous_names"]
        var extra: [String: AnyCodable] = [:]
        for (key, field) in object where !knownKeys.contains(key) {
            extra[key] = field
        }
        var member = GroupMember(
            memberID: object["member_id"]?.stringValue,
            profile: object["profile"]?.stringValue,
            handle: object["handle"]?.stringValue,
            displayName: object["display_name"]?.stringValue,
            target: object["target"]?.objectValue,
            extra: extra
        )
        member.previousNames = (object["previous_names"]?.arrayValue ?? [])
            .compactMap { $0.stringValue }
            .filter { !$0.isEmpty }
        return member
    }

    static func actor(_ value: AnyCodable?) -> GroupActor {
        let object = value?.objectValue ?? [:]
        return GroupActor(
            kind: object["kind"]?.stringValue ?? "unknown",
            id: object["id"]?.stringValue ?? "",
            profile: object["profile"]?.stringValue,
            displayName: object["display_name"]?.stringValue,
            connectionID: object["connection_id"]?.stringValue
        )
    }

    static func event(_ value: AnyCodable?) -> GroupEvent? {
        guard let object = value?.objectValue,
              let roomID = object["room_id"]?.stringValue,
              let seq = HermesClient.exactIntValue(object["seq"]), seq >= 1 else { return nil }
        return GroupEvent(
            roomID: roomID,
            seq: seq,
            eventID: object["event_id"]?.stringValue ?? "",
            kind: object["kind"]?.stringValue ?? "unknown",
            actor: actor(object["actor"]),
            authorityEpoch: HermesClient.exactIntValue(object["authority_epoch"]),
            payload: object["payload"]?.objectValue ?? [:],
            createdAt: object["created_at"]?.doubleValue ?? 0,
            // An empty name counts as none (yours), as the people's `posts` drop it.
            post: object["post"]?.objectValue.map {
                GroupEventPost(by: $0["by"]?.stringValue.flatMap {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
                })
            }
        )
    }

    static func room(_ value: AnyCodable?) -> GroupRoom? {
        guard let object = value?.objectValue,
              let roomID = object["room_id"]?.stringValue?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !roomID.isEmpty else { return nil }
        return GroupRoom(
            roomID: roomID,
            name: object["name"]?.stringValue ?? roomID,
            members: (object["members"]?.arrayValue ?? []).compactMap(member),
            authorityGatewayID: object["authority_gateway_id"]?.stringValue ?? "",
            authorityEpoch: HermesClient.exactIntValue(object["authority_epoch"]) ?? 1,
            revision: HermesClient.exactIntValue(object["revision"]) ?? 0,
            createdAt: object["created_at"]?.doubleValue ?? 0,
            updatedAt: object["updated_at"]?.doubleValue ?? 0,
            disbandedAt: object["disbanded_at"]?.doubleValue,
            latestSeq: HermesClient.exactIntValue(object["latest_seq"])
        )
    }

    /// `context` is `groups.state`'s room settings, kept with the status.
    static func driverStatus(_ value: AnyCodable?, context: AnyCodable? = nil) -> GroupDriverStatus? {
        guard let object = value?.objectValue else { return nil }
        var counts: [String: Int] = [:]
        for (key, count) in object["counts"]?.objectValue ?? [:] {
            if let number = HermesClient.exactIntValue(count) { counts[key] = number }
        }
        let pending = (object["pending_actions"]?.arrayValue ?? []).compactMap { $0.objectValue }
        let routes = (object["peer_routes"]?.arrayValue ?? []).compactMap { row -> GroupPeerRoute? in
            guard let route = row.objectValue, let memberID = nonEmptyMemberID(route) else { return nil }
            return GroupPeerRoute(memberID: memberID, status: .init(wire: route["status"]?.stringValue ?? ""))
        }
        var activity: [GroupMemberActivity]?
        if let rows = object["member_activity"]?.arrayValue {
            activity = rows.compactMap { row -> GroupMemberActivity? in
                guard let task = row.objectValue, let memberID = nonEmptyMemberID(task) else { return nil }
                return GroupMemberActivity(memberID: memberID, status: task["status"]?.stringValue ?? "",
                                           threadID: task["thread_id"]?.stringValue)
            }
        }
        var status = GroupDriverStatus(
            running: object["running"]?.boolValue ?? false,
            working: object["working"]?.boolValue ?? false,
            blocked: object["blocked"]?.boolValue ?? false,
            counts: counts,
            pendingActions: pending,
            peerRoutes: routes,
            memberActivity: activity
        )
        status.maxContinues = HermesClient.exactIntValue(object["max_continues"])
        status.routingModes = object["routing_modes"]?.arrayValue?.compactMap(\.stringValue)
        status.roomContext = context?.objectValue.map(GroupRoomContext.init(object:))
        status.maxRounds = HermesClient.exactIntValue(object["max_rounds"]).flatMap { $0 > 0 ? $0 : nil }
        return status
    }

    private static func nonEmptyMemberID(_ row: [String: AnyCodable]) -> String? {
        guard let id = row["member_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty else { return nil }
        return id
    }

    static func logPage(_ result: AnyCodable?) -> GroupLogPage? {
        guard let object = result?.objectValue,
              let latest = HermesClient.exactIntValue(object["latest_seq"]) else { return nil }
        let events = (object["events"]?.arrayValue ?? []).compactMap(event)
        let authority = object["authority"]?.objectValue ?? [:]
        return GroupLogPage(
            events: events,
            cursor: HermesClient.exactIntValue(object["cursor"]) ?? events.last?.seq ?? 0,
            latestSeq: latest,
            hasMore: object["has_more"]?.boolValue ?? false,
            authorityGatewayID: authority["gateway_id"]?.stringValue ?? "",
            authorityEpoch: HermesClient.exactIntValue(authority["epoch"]) ?? 0
        )
    }
}

// MARK: - Replay assembly

/// The room-log replay engine: turns `groups.log` pages into one ordered,
/// duplicate-free event list. Pure and deterministic so initial history,
/// incremental polling, reconnect, and retries are unit-pinned.
///
/// Rules:
/// - The cursor advances ONLY over accepted events; an event at or below the
///   cursor is a replay and is dropped (identity is the monotonic `seq`,
///   never event text).
/// - Pages arrive ascending from the gateway; an out-of-order page is
///   defensively sorted. A GAP (the first accepted event past cursor+1)
///   adopts the events AND raises `hasGap` so the caller can resync through
///   `groups.state` instead of silently rendering a truncated room.
/// - Events for a different room are refused outright.
/// - `replaceAll` is the reconnect resync: authoritative tail rebuild.
/// - Polling never grows the list past `retainedLimit`: once it does, the
///   oldest events go, back down to the `tailWindow` an open room fetches.
///   The cursor is kept separately, so trimming never replays anything.
struct GroupRoomReplay: Equatable, Codable {
    /// The bounded tail an open or resynced room fetches (upstream keeps
    /// 200, GROUP_CHAT_HISTORY_LIMIT).
    static let tailWindow = 200
    /// Polling trims back to `tailWindow` only after this many, so a reader
    /// scrolled up sees the oldest rows go once per 200 new events, not on
    /// every poll.
    static let retainedLimit = 2 * tailWindow

    /// Events accepted so far, ascending by seq. Includes every accepted
    /// kind; presentation filters.
    private(set) var events: [GroupEvent] = []
    private(set) var cursor = 0
    private(set) var hasGap = false
    /// The last page authority seen (`groups.log` `authority` block).
    private(set) var authorityGatewayID = ""
    private(set) var authorityEpoch = 0

    /// The room this replay is bound to; a foreign page never bleeds in.
    let roomID: String

    /// The `since_seq` the next `groups.log` call must send.
    var sinceSeq: Int { cursor }

    var lastChatMessage: GroupEvent? { events.last(where: \.isChatMessage) }

    /// Its newest `tailWindow` events, as the phone keeps them.
    var keptTail: GroupRoomReplay {
        var tail = self
        tail.events = Array(events.suffix(Self.tailWindow))
        return tail
    }

    init(roomID: String) {
        self.roomID = roomID
    }

    /// Adopt the INITIAL bounded tail (the room open path). The window's
    /// truncation point is by design, not a gap: the cursor jumps straight
    /// to the page's last accepted event and `hasGap` stays false no matter
    /// how much older history exists above the window.
    mutating func adoptInitialTail(page: GroupLogPage) {
        let incoming = page.events
            .filter { $0.roomID == roomID }
            .sorted { $0.seq < $1.seq }
        events = incoming
        cursor = incoming.last?.seq ?? 0
        hasGap = false
        if !page.authorityGatewayID.isEmpty {
            authorityGatewayID = page.authorityGatewayID
            authorityEpoch = page.authorityEpoch
        }
    }

    /// Whether adopting `page` would skip unseen events: this room's events
    /// past the cursor must run contiguously from `cursor + 1`. A contiguous
    /// multi-event delta is an ordinary poll, not a gap.
    func pageSkipsAhead(_ page: GroupLogPage) -> Bool {
        let seqs = Set(page.events.filter { $0.roomID == roomID && $0.seq > cursor }.map(\.seq))
        var expected = cursor + 1
        for seq in seqs.sorted() {
            if seq != expected { return true }
            expected += 1
        }
        return false
    }

    /// The bots' messages this replay holds and `old` didn't (Read replies
    /// aloud reads them): a resync's fill below the user's own send
    /// included, history below `old`'s first event not.
    func memberMessages(since old: GroupRoomReplay) -> [GroupEvent] {
        let seen = Set(old.events.map(\.seq))
        let floor = old.events.first?.seq ?? 0
        return events.filter { $0.seq > floor && !seen.contains($0.seq) && $0.isMemberMessage }
    }

    /// Adopt one incremental page. An empty page (fresh room, or nothing
    /// new) is a no-op.
    mutating func adopt(page: GroupLogPage) {
        let incoming = page.events
            .filter { $0.roomID == roomID && $0.seq > cursor }
            .sorted { $0.seq < $1.seq }
        for event in incoming {
            // Re-checked per event: duplicates inside one page lose to the
            // advancing cursor.
            guard event.seq > cursor else { continue }
            if event.seq > cursor + 1 { hasGap = true }
            events.append(event)
            cursor = event.seq
        }
        if events.count > Self.retainedLimit {
            events.removeFirst(events.count - Self.tailWindow)
        }
        if !page.authorityGatewayID.isEmpty {
            authorityGatewayID = page.authorityGatewayID
            authorityEpoch = page.authorityEpoch
        }
    }

    /// Full resync: rebuild from an authoritative page (a reconnect after a
    /// gap, or a moved authority). The gap flag clears — the new page IS the
    /// new truth, and a bounded tail's truncation point is by design, so this
    /// shares the initial-tail semantics.
    mutating func replaceAll(page: GroupLogPage) {
        adoptInitialTail(page: page)
    }
}

// MARK: - Send outbox

/// The room composer's retry-key keeper. `groups.send` is idempotent by the
/// CLIENT event id, so one logical message keeps its id until an ACCEPTED
/// send replaces it: a retry of the SAME text after an ambiguous failure
/// reuses the id and the gateway deduplicates instead of posting a twin.
/// A DIFFERENT text is a new logical message and is refused while one is
/// pending — the caller surfaces the pending row for an explicit retry, so
/// no text is ever silently swallowed or silently replaced.
struct GroupRoomOutbox: Equatable {
    struct Pending: Equatable {
        let text: String
        let eventID: String
        /// A reply's thread, kept for its retry; nil opens its own.
        var threadID: String? = nil
        /// Its Hermes attachments, sent again with a retry.
        var attachments: [GroupRoomAttachment] = []
    }

    private(set) var pending: Pending?

    /// Whether `text` may be sent right now: yes when nothing is pending or
    /// when it IS the pending text (a retry).
    func accepts(text: String) -> Bool {
        guard let pending else { return true }
        return pending.text == text
    }

    /// Begin (or re-begin) a send of `text`. A retry of the still-pending
    /// message returns the SAME pending row untouched; the caller MUST have
    /// consulted `accepts(text:)` first — a different text is a new logical
    /// message and is refused there, never silently replaced here.
    mutating func beginSend(
        text: String,
        threadID: String? = nil,
        attachments: [GroupRoomAttachment] = [],
        mintEventID: () -> String
    ) -> Pending {
        if let pending {
            assert(pending.text == text, "Different text while a send is pending — refuse via accepts(text:), never replace")
            return pending
        }
        let created = Pending(text: text, eventID: mintEventID(), threadID: threadID, attachments: attachments)
        pending = created
        return created
    }

    /// The gateway accepted the event: the logical message is settled.
    mutating func accept(eventID: String) {
        if pending?.eventID == eventID { pending = nil }
    }

    /// The id the gateway files a user message under: `user:` plus the
    /// SHA-256 hex of the client event id — upstream
    /// `gateway.hosted_rooms.user_event_id`. The id is trimmed first because
    /// the gateway's `identifier()` validator strips it before hashing. It lets a polled or replayed
    /// event settle a send whose own response never arrived.
    static func serverEventID(forClientEventID clientEventID: String) -> String {
        let trimmed = clientEventID.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        return "user:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Settle the pending send when `events` carry its server-side twin (an
    /// ambiguous send that did land). Returns whether it settled. Only the
    /// fetched events are searched, and the opening tail and resyncs are
    /// bounded to the replay window (200 events). A twin older than that
    /// stays pending, and its retry is still safe: it reuses the same id,
    /// so the gateway deduplicates it.
    @discardableResult
    mutating func settle(from events: [GroupEvent]) -> Bool {
        guard let pending else { return false }
        let serverID = Self.serverEventID(forClientEventID: pending.eventID)
        guard events.contains(where: { $0.eventID == serverID }) else { return false }
        self.pending = nil
        return true
    }

    mutating func discard() { pending = nil }
}

// MARK: - Create idempotency

/// The create sheet's room-id keeper. `groups.create` deduplicates on the
/// client-minted `room_id`, so one id belongs to exactly one set of inputs:
/// a retry of an ambiguous create with the SAME name and roster reuses it
/// (the gateway returns the room it may already have made), while edited
/// inputs are a different room and get a fresh id — reusing the old one
/// would recover the first attempt's room or be refused.
enum GroupCreateAttempt {
    struct Inputs: Equatable {
        let name: String
        let members: Set<String>
    }

    static func mintRoomID() -> String {
        "conduit-\(UUID().uuidString.lowercased())"
    }

    static func roomID(for inputs: Inputs, current: String, attempted: Inputs?) -> String {
        guard let attempted, attempted != inputs else { return current }
        return mintRoomID()
    }
}

// MARK: - Room mention presentation

/// Semantic @mention classification for room transcripts and the room
/// composer, mirroring upstream `group-rounds.parseGroupChatMentions` +
/// `group-mention-text.tsx`: a token is STYLED exactly when upstream would
/// style it — unknown handles and e-mail addresses stay plain prose.
/// Recognized mentions render as inline accent text, never pills.
enum GroupRoomMentions {
    /// Upstream's styling regex is `[a-z0-9][a-z0-9._-]*`; this client also
    /// accepts `:`, matching the gateway driver's own `_MENTION_RE`. The
    /// result is one unknown token for a Matrix-style id (never a false
    /// mention split), at the cost of not styling the `@user` prefix of
    /// `@user:matrix.id` the way upstream's presentation-only path does.
    /// A tag must start the text or follow whitespace, so `a@all` or
    /// `name@user.example` stay plain prose.
    static let mentionScanRegex = try? NSRegularExpression(
        pattern: "(?<!\\S)@([a-z0-9][a-z0-9._:-]*)",
        options: [.caseInsensitive]
    )

    enum Kind {
        case agent
        case broadcast
        case human
    }

    /// What a lone `@token` means in this room, or nil when routing ignores
    /// it. Room routing belongs to the gateway driver; this is presentation
    /// only. Like upstream's styling parser, membership is recognized by
    /// EVERY resolvable form of a member — the exact ids/handle/display
    /// name, their slug/collapsed reductions, the title's FIRST WORD
    /// ("Research Buddy" → @research), and `previous_names` gap-fill.
    static func classify(token: String, members: [GroupMember]) -> Kind? {
        resolve(token: token, members: members)?.kind
    }

    /// `classify`, plus which member an agent mention names.
    static func resolve(token: String, members: [GroupMember]) -> (kind: Kind, member: GroupMember?)? {
        let handle = token.lowercased()
        if handle == "user" { return (.human, nil) }
        if handle == "all" || handle == "everyone" { return (.broadcast, nil) }
        let collapsed = handle
            .replacingOccurrences(of: ".", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
        for member in members {
            let candidates = [member.handle, member.memberID, member.profile, member.displayName]
                .compactMap { $0 } + member.previousNames
            for candidate in candidates {
                let lowered = candidate.lowercased()
                if lowered == handle || lowered == collapsed { return (.agent, member) }
                if BotMentions.mentionNameForms(candidate).contains(handle) { return (.agent, member) }
                // Upstream styles the title's first word too.
                if let firstWord = lowered.split(separator: " ").first,
                   String(firstWord) == handle { return (.agent, member) }
            }
            let stripped = candidateCollapsedForm(candidates)
            if !stripped.isEmpty, stripped == collapsed { return (.agent, member) }
        }
        return nil
    }

    /// The URL scheme a recognized mention is linked with for Markdown
    /// rendering; the host is its kind. Never opened: the text bridge
    /// styles these links as mentions instead (see `SelectableTextView`).
    static let linkScheme = "conduit-mention"

    /// The kind a mention link names, or nil for any other URL.
    static func kind(ofLink url: URL) -> Kind? {
        guard url.scheme == linkScheme else { return nil }
        switch url.host {
        case "agent": return .agent
        case "broadcast": return .broadcast
        case "human": return .human
        default: return nil
        }
    }

    /// The color an agent mention link carries: the named bot's own, as
    /// "#RRGGBB", so the tag matches who it names.
    static func tint(ofLink url: URL) -> CustomAccentColor? {
        guard kind(ofLink: url) == .agent,
              let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "c" })?.value else { return nil }
        return CustomAccentColor(hex: "#" + value)
    }

    /// `text` with every recognized mention turned into a mention link, so
    /// the full Markdown renderer can style them. Code (fenced blocks and
    /// inline spans) is left alone: a tag there is code, not a mention.
    /// `tints` are the members' colors by `identityKey`.
    static func linkingMarkdown(
        _ text: String,
        members: [GroupMember],
        tints: [String: CustomAccentColor] = [:]
    ) -> String {
        guard let regex = mentionScanRegex, text.contains("@") else { return text }
        var fence: MarkdownFence?
        let lines = text.components(separatedBy: "\n").map { line -> String in
            // A fence inside a quote is a fence too.
            let trimmed = line
                .replacingOccurrences(of: "^\\s*(?:>\\s?)*", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if let open = fence {
                // As MarkdownText reads it: a ```` block's ``` line is code.
                if open.closes(trimmed) { fence = nil }
                return line
            }
            if let open = MarkdownFence.opening(trimmed) {
                fence = open
                return line
            }
            guard line.contains("@") else { return line }
            // Code spans keep their tags, and so do links' labels: a link
            // can't hold another.
            return HermesSessionReference.outsideInlineCode(line) { segment in
                HermesSessionReference.outsideLinks(segment) { prose in
                    linking(prose, regex: regex, members: members, tints: tints)
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func linking(
        _ prose: String,
        regex: NSRegularExpression,
        members: [GroupMember],
        tints: [String: CustomAccentColor]
    ) -> String {
        var result = prose
        let range = NSRange(prose.startIndex..., in: prose)
        for match in regex.matches(in: prose, range: range).reversed() {
            guard let tokenRange = Range(match.range(at: 1), in: prose),
                  let fullRange = Range(match.range, in: result) else { continue }
            let token = String(prose[tokenRange])
            guard let resolved = resolve(token: token, members: members) else { continue }
            var target: String
            switch resolved.kind {
            case .agent: target = "agent"
            case .broadcast: target = "broadcast"
            case .human: target = "human"
            }
            if let key = resolved.member?.identityKey, let tint = tints[key] {
                target += "?c=" + String(tint.hex.dropFirst())
            }
            result.replaceSubrange(fullRange, with: "[@\(token)](\(linkScheme)://\(target))")
        }
        return result
    }

    /// A word joiner after each `@` that starts a tag: the text reads the
    /// same, but the gateway no longer routes it. Quoted text goes out like
    /// this, so quoting a message that names a bot doesn't wake that bot.
    static func defanged(_ text: String) -> String {
        text.replacingOccurrences(
            of: "@(?=[A-Za-z0-9])",
            with: "@\u{2060}",
            options: .regularExpression
        )
    }

    /// `text` without the word joiners `defanged` added, for display.
    static func refanged(_ text: String) -> String {
        text.replacingOccurrences(of: "@\u{2060}", with: "@")
    }

    /// The separator-stripped form of the member's most identity-bearing
    /// name (handle → profile → id), upstream's collapsed fallback.
    private static func candidateCollapsedForm(_ candidates: [String]) -> String {
        for candidate in candidates {
            let stripped = candidate
                .replacingOccurrences(of: ".", with: "")
                .replacingOccurrences(of: "-", with: "")
                .replacingOccurrences(of: "_", with: "")
                .lowercased()
            if !stripped.isEmpty { return stripped }
        }
        return ""
    }
}

// MARK: - Room recipients

/// The bots picked in the room composer's "To" row, as tags ahead of the
/// message: the gateway routes on tags in the text, and a message with none
/// goes to every member.
enum GroupRoomRecipients {
    /// `text` addressed to `handles` as well: each one the text doesn't
    /// already tag goes in front, in the order picked.
    static func addressing(_ text: String, to handles: [String], members: [GroupMember]) -> String {
        let tagged = Set(
            GroupRoomTurns.resolveMentions(in: [text], members: members, defaultAll: false)
                .compactMap { $0.handle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )
        // A pick for a bot that has since left the room would leave no
        // routable tag, and an untagged message reaches every member.
        let routable = Set(pickable(members).compactMap {
            $0.handle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        var seen = Set<String>()
        let missing = handles.filter { handle in
            let key = handle.lowercased()
            return routable.contains(key) && !tagged.contains(key) && seen.insert(key).inserted
        }
        guard !missing.isEmpty else { return text }
        let tags = missing.map { "@" + $0 }.joined(separator: " ")
        return text.isEmpty ? tags : tags + " " + text
    }

    /// The members the "To" row offers: those with a handle the gateway
    /// can route, each once, and not out of a room over Links.
    static func pickable(_ members: [GroupMember]) -> [GroupMember] {
        var seen: Set<String> = ["all", "everyone", "user"]
        return members.filter { member in
            guard member.out == nil, let handle = member.handle?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !handle.isEmpty else { return false }
            return seen.insert(handle.lowercased()).inserted
        }
    }
}

/// One bot on its way to the room composer's "To" row. Each request has
/// its own id, so picking the same bot again still lands.
struct RoomRecipientRequest: Equatable {
    let id = UUID()
    let handle: String
}

// MARK: - Room replies

/// A whole room message quoted into the next one, like a chat's reply
/// envelope (`ReplyQuoteEnvelope`) but naming whose message it was, since a
/// room has several speakers. The quote and the name are defanged, so only
/// the user's own words address anyone:
///
///     [Replying to Atlas]
///     > the earlier message
///
///     the user's message
enum GroupRoomReplyQuote {
    private static let prefix = "[Replying to "

    static func outboundText(quoting text: String, author: String, message: String) -> String {
        let quote = ChatQuote.blockquote(GroupRoomMentions.defanged(text))
        guard !quote.isEmpty else { return message }
        let name = GroupRoomMentions.defanged(
            author.replacingOccurrences(of: "]", with: ")").replacingOccurrences(of: "\n", with: " ")
        )
        return "\(prefix)\(name)]\n\(quote)\n\n\(message)"
    }

    /// Splits a sent message back into whose message it quoted, the quote
    /// and the user's own words, or nil when it is not a room reply.
    static func parse(_ content: String) -> (author: String, quote: String, message: String)? {
        guard content.hasPrefix(prefix),
              let lineEnd = content.firstIndex(of: "\n") else { return nil }
        let header = content[..<lineEnd]
        guard header.hasSuffix("]") else { return nil }
        let author = String(header.dropFirst(prefix.count).dropLast())
        guard !author.isEmpty,
              let body = ReplyQuoteEnvelope.parse(ReplyQuoteEnvelope.marker + String(content[lineEnd...])) else { return nil }
        return (
            GroupRoomMentions.refanged(author),
            GroupRoomMentions.refanged(body.quote),
            body.message
        )
    }
}

// MARK: - Room turn presentation

/// Turn-level presentation for a hosted room log, ported from the gateway's
/// Discussion policy (`gateway/hosted_room_discussion.py`, `plan_next_task`).
///
/// The log's `turn.*` events are PER MEMBER TURN (actor: the gateway;
/// `payload.member_id` names the member), while the room as a whole settles
/// only with `room.activity` (`status` settled|bounded). The driver status
/// says THAT the room is working but not WHO; the Discussion policy is a pure
/// function of the log, so replaying it here names the member whose turn is
/// running. Presentation only — routing stays the gateway's.
enum GroupRoomTurns {
    /// Whether Group Info offers per-room choices for your agents: only
    /// beside other people's agents, and only once the room's people read
    /// says it isn't a room of only your own Hermes (`ownHermes` nil until
    /// then), so such a room never paints or reads them first.
    static func offersChoices(canSet: Bool, members: [GroupMember], ownHermes: Bool?) -> Bool {
        canSet && members.contains(where: \.isPeer) && ownHermes == false
    }

    /// `MAX_DISCUSSION_ROUNDS` / `MAX_DISCUSSION_MESSAGES` upstream.
    static let maxRounds = 3
    static let maxMessages = 10

    /// Kinds that end a member's turn for this presentation. Upstream's
    /// policy also counts `turn.deferred`, but a deferred task stays in the
    /// driver's queue and runs again under a later execution generation
    /// (`_derive_member_watermarks` allows a later terminal for it), so the
    /// deferred member is still the one the room is waiting on.
    static let terminalKinds: Set<String> = ["turn.settled", "turn.failed", "turn.cancelled"]

    /// The gateway's `_MENTION_RE`: no leading-whitespace rule, exact handle.
    /// Deliberately looser than the styling regex: `a@all` routes as a
    /// broadcast upstream even though it renders as prose.
    private static let routingMentionRegex = try? NSRegularExpression(
        pattern: "@([A-Za-z0-9][A-Za-z0-9._:-]*)",
        options: [.caseInsensitive]
    )

    /// Whether a log event deserves its own transcript row. A member turn
    /// that settled, replied or passed, is on its pill under the title
    /// (`memberStatuses`), as on Desktop, and a deferred turn is re-run by
    /// the driver, so neither is news. A failed or stopped turn keeps its
    /// row: it says what went wrong where it happened.
    static func isVisible(_ event: GroupEvent) -> Bool {
        switch event.kind {
        case "turn.settled":
            // Passed or replied: the member's pill under the title says so.
            return false
        case "turn.failed", "turn.cancelled":
            return true
        case "room.activity":
            // Settled is the title's; a turn limit keeps its row (Continue).
            return roomActivityOutcome(event) != .settled
        default:
            // Every other per-member turn kind, including ones this client
            // predates, is bookkeeping: the placeholder bubble covers it.
            return !event.kind.hasPrefix("turn.")
        }
    }

    /// How much of a linked member's failure the room screen shows.
    static let maxFailureDetailCharacters = 300

    /// Why a member on another Hermes failed its turn, as that member's
    /// bridge wrote it ("Laifu's Hermes didn't answer."), on one line and
    /// cut at `maxFailureDetailCharacters`. Nil for your own agents, whose
    /// error is Hermes' raw one, and for any other kind.
    static func failureDetail(_ event: GroupEvent, members: [GroupMember]) -> String? {
        guard event.kind == "turn.failed", member(for: event, members: members)?.isPeer == true,
              let error = event.payload["error"]?.stringValue else { return nil }
        let line = error.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return String(line.prefix(maxFailureDetailCharacters))
    }

    enum RoomActivityOutcome: Equatable {
        case settled
        case bounded
        /// A status this client predates: neutral, never "settled".
        case other
    }

    /// What a `room.activity` event says about the room. Only `settled` and
    /// `bounded` end a Discussion upstream.
    static func roomActivityOutcome(_ event: GroupEvent) -> RoomActivityOutcome {
        switch event.payload["status"]?.stringValue {
        case "settled": return .settled
        case "bounded": return .bounded
        default: return .other
        }
    }

    /// The member a turn event is about, by `payload.member_id`.
    static func member(for event: GroupEvent, members: [GroupMember]) -> GroupMember? {
        guard let id = event.payload["member_id"]?.stringValue else { return nil }
        return member(withID: id, in: members)
    }

    /// The member who said a message: the one its payload names (as
    /// `member(for:)` finds it), else, when the payload names none, the one
    /// member its actor's id matches (an explicit member id, else a profile no
    /// other member shares). In that fallback an ambiguous or unknown id finds nobody.
    static func speaker(of event: GroupEvent, members: [GroupMember]) -> GroupMember? {
        if event.payload["member_id"]?.stringValue != nil { return member(for: event, members: members) }
        guard event.actor.kind == "member" else { return nil }
        let id = event.actor.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !id.isEmpty else { return nil }
        let byID = members.filter { $0.memberID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == id }
        if !byID.isEmpty { return only(byID) }
        let byProfile = members.filter {
            $0.profile?.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(id) == .orderedSame
        }
        return only(byProfile)
    }

    /// The one member a match names; a member in the room now goes before
    /// one taken out who shares its profile (#4733's review), so a profile
    /// that left and came back still names its speaker. Only when every match
    /// is this gateway's own: a former peer's message must never read its
    /// files through a local member's profile (#4762's review).
    private static func only(_ matches: [GroupMember]) -> GroupMember? {
        if matches.count == 1 { return matches[0] }
        guard matches.allSatisfy({ localProfile(of: $0) != nil }) else { return nil }
        let current = matches.filter { !$0.isFormer }
        return current.count == 1 ? current[0] : nil
    }

    /// The profile on the connected Hermes a member's files live under: a
    /// local member's own, never another gateway's bot, whose paths name
    /// files on its own host.
    static func localProfile(of member: GroupMember?) -> String? {
        guard let member else { return nil }
        let kind = member.target?["kind"]?.stringValue
        guard kind == nil || kind == "local",
              let profile = member.profile?.trimmingCharacters(in: .whitespacesAndNewlines), !profile.isEmpty
        else { return nil }
        return profile
    }

    /// The members as this gateway's own bots are named now. A room keeps
    /// the name each bot had when it joined, so a bot renamed since (from a
    /// long press in Conduit, or in Desktop) would keep its old name there.
    /// Only a local member's profile is looked up; another gateway's bot
    /// keeps the room's name. The old name stays a known name for tags.
    static func members(_ members: [GroupMember], namedBy roster: [BotProfile]) -> [GroupMember] {
        guard !roster.isEmpty else { return members }
        return members.map { member in
            let kind = member.target?["kind"]?.stringValue
            guard kind == nil || kind == "local" else { return member }
            guard let profile = member.profile?.trimmingCharacters(in: .whitespacesAndNewlines), !profile.isEmpty,
                  let bot = roster.first(where: { $0.name.caseInsensitiveCompare(profile) == .orderedSame })
            else { return member }
            let label = bot.displayLabel
            let old = member.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard label != old else { return member }
            var renamed = GroupMember(
                memberID: member.memberID,
                profile: member.profile,
                handle: member.handle,
                displayName: label,
                target: member.target,
                extra: member.extra
            )
            // The room's name for it and the bot's own rename history.
            renamed.previousNames = member.previousNames
            renamed.owner = member.owner
            renamed.isYours = member.isYours
            renamed.isFormer = member.isFormer
            renamed.out = member.out
            for name in [old] + bot.previousNames where !name.isEmpty && !renamed.previousNames.contains(name) {
                renamed.previousNames.append(name)
            }
            return renamed
        }
    }

    /// The members as `people` (keyed by member id) shows them: how each is
    /// out, and for one on another Hermes, its owner or that it's yours.
    static func members(_ members: [GroupMember], people: [String: RoomPerson]) -> [GroupMember] {
        guard !people.isEmpty else { return members }
        return members.map { member in
            guard let id = member.memberID,
                  let person = people.first(where: { $0.key.caseInsensitiveCompare(id) == .orderedSame })?.value
            else { return member }
            var known = member
            // Out stays out: an older read can't put one back in.
            known.out = person.out ?? member.out
            if member.isPeer {
                if person.isYours {
                    known.isYours = true
                } else if let owner = person.owner {
                    known.owner = owner
                }
            }
            return known
        }
    }

    /// A copy's members with your agents that are out, as its invite's
    /// `gone` names them by handle: yours, and how they went. Once yours
    /// leave, the copy lists them as another's, as the host names you.
    static func members(_ members: [GroupMember], gone: [RoomInvite.Agent]) -> [GroupMember] {
        let handles = Dictionary(
            gone.compactMap { agent in agent.handle.map { ($0.lowercased(), agent.reason) } },
            uniquingKeysWith: { first, _ in first }
        )
        guard !handles.isEmpty else { return members }
        return members.map { member in
            // Yours still listed as yours too, when the copy wasn't read again.
            guard let handle = member.handle?.lowercased(), let reason = handles[handle] else { return member }
            var known = member
            known.isYours = member.isPeer || member.isYours
            known.out = reason.flatMap(RoomMemberOut.init(rawValue:))
            return known
        }
    }

    /// Whose another person's agent is, for the chip beside its name in
    /// its bubble (GroupMemberOwnerChip); nil for yours and an unnamed one,
    /// and for every bot in a room of only your own Hermes (`ownHermes`).
    static func shownOwner(of member: GroupMember?, ownHermes: Bool = false) -> String? {
        guard let member, member.isPeer, !member.isYours, !ownHermes,
              let owner = member.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty else { return nil }
        return owner
    }

    /// Group Info's line under a member: whose agent it is. In a room of
    /// only your own Hermes (`ownHermes`) a far bot is yours too, on the
    /// Hermes its Link names.
    static func ownerLine(of member: GroupMember, ownHermes: Bool = false) -> String {
        let whose: String
        let owner = member.owner?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !member.isPeer || member.isYours {
            whose = AppLocalization.string("Your agent", table: .rooms)
        } else if ownHermes {
            whose = owner.isEmpty
                ? AppLocalization.string("Your agent, on your other Hermes", table: .rooms)
                : AppLocalization.string("Your agent, on \(owner)", table: .rooms)
        } else if let owner = member.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
            whose = AppLocalization.string("\(owner)'s agent", table: .rooms)
        } else {
            whose = AppLocalization.string("On another Hermes", table: .rooms)
        }
        guard let out = member.out else { return whose }
        return AppLocalization.string("\(whose) · \(RoomLeaveText.outLine(out))")
    }

    /// The member's name for captions, never empty: a member with no name
    /// fields at all reads as "A member".
    static func displayName(of member: GroupMember) -> String {
        for candidate in [member.displayName, member.handle, member.profile, member.memberID] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trimmed.isEmpty { return trimmed }
        }
        return AppLocalization.string("A member", table: .rooms)
    }

    /// Who a `room.members_changed` event brought in and took out, by
    /// member id (issue 4704): its `members` against its
    /// `previous_members`. Nil for a payload without both lists.
    static func membersChange(_ event: GroupEvent) -> (joined: [GroupMember], left: [GroupMember])? {
        guard event.kind == "room.members_changed",
              let after = event.payload["members"]?.arrayValue,
              let before = event.payload["previous_members"]?.arrayValue else { return nil }
        let now = after.compactMap(GroupDecoders.member)
        let was = before.compactMap(GroupDecoders.member)
        func key(_ member: GroupMember) -> String { member.identityKey.lowercased() }
        let nowKeys = Set(now.map(key))
        let wasKeys = Set(was.map(key))
        return (now.filter { !wasKeys.contains(key($0)) }, was.filter { !nowKeys.contains(key($0)) })
    }

    /// Members a room's log names as taken out who aren't in it now, so
    /// what they said before they left keeps their names (issue 4704).
    static func formerMembers(in events: [GroupEvent], besides members: [GroupMember]) -> [GroupMember] {
        var seen = Set(members.map { $0.identityKey.lowercased() })
        var former: [GroupMember] = []
        for event in events {
            guard let change = membersChange(event) else { continue }
            for member in change.left where seen.insert(member.identityKey.lowercased()).inserted {
                var gone = member
                gone.isFormer = true
                former.append(gone)
            }
        }
        return former
    }

    /// The member whose turn the driver is running (or will run next) for
    /// the room's pending Discussion, or nil when the log says the room is
    /// idle. Mirrors `plan_next_task` except the per-member watermark skip,
    /// which never changes the pick for a live Discussion: a round-0
    /// responder always has the new user message unseen, and a later-round
    /// responder was cited after it last spoke. `context` is the room's
    /// settings as the host last gave them, for a discussion whose own
    /// `room.context_set` is older than the events kept. `roundLimit` is
    /// the host's `max_rounds` where it says (else the default).
    static func pendingResponder(
        events: [GroupEvent], members: [GroupMember], context: GroupRoomContext? = nil, roundLimit: Int? = nil
    ) -> GroupMember? {
        guard !members.isEmpty, let discussion = pendingDiscussion(events) else { return nil }
        let route = Self.route(of: discussion, events: events, members: members, context: context)
        let firstRound: [GroupMember]
        switch route {
        case .leadChoosing(let lead):
            // The lead's routing turn runs before anyone answers.
            return lead
        case .routerChoosing:
            return nil
        case .routed(let picked, _):
            firstRound = picked
        case .unrouted:
            firstRound = resolveMentions(
                in: [discussion.payload["text"]?.stringValue ?? ""], members: members, defaultAll: true
            )
        }
        let threadID = discussion.threadID ?? ""
        let committed = Set(events.compactMap { event -> String? in
            guard event.kind == "turn.settled" else { return nil }
            return event.payload["message_event_id"]?.stringValue
        })
        let threadMessages = events.filter { event in
            (event.threadID ?? "") == threadID
                && (event.isUserMessage || (event.isMemberMessage && committed.contains(event.eventID)))
        }
        let discussionMessages = threadMessages.filter { $0.seq >= discussion.seq }
        let memberMessages = threadMessages.filter {
            $0.isMemberMessage && $0.payload["discussion_event_id"]?.stringValue == discussion.eventID
        }
        // Each Continue grants the discussion another full budget.
        let continues = continuedEvents(of: discussion.eventID, in: events)
        let budgets = continues.count + 1
        guard memberMessages.count < maxMessages * budgets else { return nil }

        // The lead's routing turn is not its round-0 answer: neither the
        // task the route names nor any other round-0 receipt that read the
        // room only up to just before the message (a routing turn tried
        // again), since an answer reads the message itself.
        let routingTaskID = route.routingTaskID
        var leadRouted = false
        if case .routed = route {
            leadRouted = contextInForce(at: discussion.seq, in: events, current: context)?.routing == .lead
        }
        var terminals = Set<String>()
        for event in events where terminalKinds.contains(event.kind)
            && event.payload["discussion_event_id"]?.stringValue == discussion.eventID
            && (routingTaskID == nil || event.payload["task_id"]?.stringValue != routingTaskID) {
            if let round = HermesClient.exactIntValue(event.payload["round_index"]),
               let memberID = event.payload["member_id"]?.stringValue {
                if leadRouted, round == 0,
                   HermesClient.exactIntValue(event.payload["seen_through_seq"]) == discussion.seq - 1 {
                    continue
                }
                terminals.insert("\(round)|\(memberID.lowercased())")
            }
        }
        // `resume_round`: the round after the last reply before the latest
        // Continue, where the whole room picks the discussion back up when
        // nobody was cited.
        let resumeRound = continues.last.map { latest in
            1 + (memberMessages.filter { $0.seq < latest.seq }
                .compactMap { HermesClient.exactIntValue($0.payload["round_index"]) }
                .max() ?? -1)
        }

        for round in 0..<((roundLimit ?? maxRounds) * budgets) {
            var responders = round == 0 ? firstRound : unaddressedMentions(discussionMessages, members: members)
            if responders.isEmpty, round == resumeRound { responders = members }
            for member in rotate(responders, by: round)
            where !terminals.contains("\(round)|\(routingID(of: member))") {
                return member
            }
            let spokeThisRound = memberMessages.contains {
                HermesClient.exactIntValue($0.payload["round_index"]) == round
            }
            if !spokeThisRound { return nil }
        }
        return nil
    }

    /// The member answering now, from the host's own `member_activity`: a
    /// running turn first, then one stopping, else the next queued one. The host runs one
    /// discussion at a time, so this is that discussion's.
    static func activeResponder(activity: [GroupMemberActivity], members: [GroupMember]) -> GroupMember? {
        for status in ["running", "stopping", "queued"] {
            for row in activity where row.status == status {
                if let member = member(withID: row.memberID, in: members) { return member }
            }
        }
        return nil
    }

    /// Each member's status for the pills under the room's title, by
    /// `identityKey`, as Desktop reads it (`group-room-status.ts`
    /// `memberStatus`): a pending approval, then a live turn (running or
    /// stopping before queued), else the member's last outcome in its
    /// thread's current discussion (later turns win). A newer message in
    /// that thread supersedes the outcome; a message in another thread
    /// doesn't, so a failure stays shown while another thread runs. A host
    /// without `member_activity` (before 0.22.5) names its one responder
    /// from the log (`responder`). A driver that reports idle (`working`
    /// false) has no live turns, whatever rows it still lists. Only the
    /// statuses `activeResponder` knows are live; one this client predates
    /// shows nothing. A member with nothing to show is absent.
    static func memberStatuses(
        events: [GroupEvent],
        activity: [GroupMemberActivity]?,
        working: Bool? = nil,
        responder: GroupMember?,
        approvals: [GroupPendingApproval],
        members: [GroupMember],
        context: GroupRoomContext? = nil
    ) -> [String: GroupMemberStatus] {
        var statuses: [String: GroupMemberStatus] = [:]
        let discussions = currentDiscussions(events)
        // A lead's routing turn picks who answers; it isn't a reply or a
        // pass. It is the task a `room.assignment` names, or (one that
        // ended without a pick) the lead's round-0 receipt in a
        // discussion routed through it that read the room only up to just
        // before the message, as `route(of:)` reads it: an answer reads the
        // message itself. Only the lead's, and only where the message went
        // through it (not one that names someone, or a reply): an ordinary
        // bounded batch can stop at the same place.
        let routingTasks = Set(events.compactMap { event -> String? in
            event.kind == "room.assignment" ? event.payload["task_id"]?.stringValue : nil
        })
        var messages: [String: GroupEvent] = [:]
        for event in events where event.isUserMessage && !event.eventID.isEmpty {
            messages[event.eventID] = event
        }
        func isRoutingTurn(_ event: GroupEvent) -> Bool {
            if let task = event.payload["task_id"]?.stringValue, routingTasks.contains(task) { return true }
            guard let discussion = event.payload["discussion_event_id"]?.stringValue,
                  let message = messages[discussion],
                  HermesClient.exactIntValue(event.payload["round_index"]) == 0,
                  HermesClient.exactIntValue(event.payload["seen_through_seq"]) == message.seq - 1,
                  let inForce = contextInForce(at: message.seq, in: events, current: context),
                  inForce.routing == .lead,
                  routesItself(message, events: events, members: members),
                  let lead = member(withID: inForce.leadMemberID, in: members),
                  let memberID = event.payload["member_id"]?.stringValue else { return false }
            return memberID.lowercased() == routingID(of: lead)
        }
        for event in events {
            if event.kind.hasPrefix("turn."), isRoutingTurn(event) { continue }
            guard let memberID = event.payload["member_id"]?.stringValue,
                  let discussion = event.payload["discussion_event_id"]?.stringValue,
                  discussion == discussions[event.threadID ?? ""],
                  let member = member(withID: memberID, in: members) else { continue }
            let outcome: GroupMemberStatus?
            switch event.kind {
            case "turn.settled": outcome = event.payload["passed"]?.boolValue == true ? .passed : .replied
            case "turn.failed": outcome = .failed
            case "turn.cancelled": outcome = .stopped
            case "turn.deferred":
                // The driver parks a member it can't reach; it runs again later.
                outcome = event.payload["reason"]?.stringValue == "member_unavailable" ? .unavailable : nil
            default: outcome = nil
            }
            if let outcome { statuses[member.identityKey] = outcome }
        }
        if working == false {
            // Idle: outcomes and approvals only.
        } else if let activity {
            for row in activity where row.status == "queued" {
                if let member = member(withID: row.memberID, in: members) { statuses[member.identityKey] = .waiting }
            }
            for row in activity where row.status == "running" || row.status == "stopping" {
                if let member = member(withID: row.memberID, in: members) { statuses[member.identityKey] = .responding }
            }
        } else if let responder {
            statuses[responder.identityKey] = .responding
        }
        for approval in approvals {
            if let member = member(withID: approval.memberID, in: members) { statuses[member.identityKey] = .needsApproval }
        }
        return statuses
    }

    /// The pill that carries the lead's crown: the member the room's
    /// Who answers setting names as lead, while that setting is Lead.
    static func leadKey(context: GroupRoomContext?, members: [GroupMember]) -> String? {
        guard let context, context.routing == .lead,
              !context.leadMemberID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return member(withID: context.leadMemberID, in: members)?.identityKey
    }

    /// Each thread's current discussion: its newest message's event id. A
    /// thread whose message the kept events (the last 200) no longer hold
    /// takes the newest discussion its events name, so a long discussion
    /// keeps its outcomes.
    static func currentDiscussions(_ events: [GroupEvent]) -> [String: String] {
        var fromMessages: [String: String] = [:]
        var named: [String: String] = [:]
        for event in events {
            let thread = event.threadID ?? ""
            if event.isUserMessage, !event.eventID.isEmpty {
                fromMessages[thread] = event.eventID
            } else if let id = event.payload["discussion_event_id"]?.stringValue, !id.isEmpty {
                named[thread] = id
            }
        }
        return named.merging(fromMessages) { _, message in message }
    }

    /// Whether the newest message's discussion settled, nobody having more
    /// to say (its last `room.activity` is `settled`, with no Continue or
    /// Stop after it): the room's title says so while it is idle, where
    /// the transcript had "The room settled.". A message being sent
    /// (`sending`, not in the log yet) starts the next one.
    static func latestDiscussionSettled(_ events: [GroupEvent], sending: Bool = false) -> Bool {
        guard !sending else { return false }
        // The newest message, or, when the kept events start after it, the
        // newest discussion they name.
        let discussion: String
        let start: Int
        if let index = events.lastIndex(where: \.isUserMessage) {
            discussion = events[index].eventID
            start = index + 1
        } else if let named = events.last(where: { $0.payload["discussion_event_id"]?.stringValue != nil }),
                  let id = named.payload["discussion_event_id"]?.stringValue {
            discussion = id
            start = 0
        } else {
            return false
        }
        var settled = false
        for event in events[start...] {
            let ofIt = event.payload["discussion_event_id"]?.stringValue == discussion
            switch event.kind {
            case "room.activity" where ofIt: settled = roomActivityOutcome(event) == .settled
            case "room.continued" where ofIt, "room.stop_requested": settled = false
            default: break
            }
        }
        return settled
    }

    /// Whether `events` reach back to the room's first event (seq 1), so
    /// what they don't hold never happened.
    static func reachesRoomStart(_ events: [GroupEvent]) -> Bool {
        (events.first?.seq ?? 1) <= 1
    }

    /// How the pending discussion's first round is chosen, for the room's
    /// subtitle ("Ada is choosing who answers…"); nil when the room is idle.
    static func pendingRoute(
        events: [GroupEvent], members: [GroupMember], context: GroupRoomContext? = nil
    ) -> DiscussionRoute? {
        guard !members.isEmpty, let discussion = pendingDiscussion(events) else { return nil }
        return route(of: discussion, events: events, members: members, context: context)
    }

    /// Who takes a discussion's first round, as the host's routing decides.
    enum DiscussionRoute: Equatable {
        /// The room's normal rules: mentions, or everyone.
        case unrouted
        /// A lead room's lead is still picking who takes it.
        case leadChoosing(GroupMember)
        /// An automatic room's router hasn't answered yet.
        case routerChoosing
        /// The lead's `room.assignment` (with its routing turn's task id) or
        /// the router's `room.routed`.
        case routed([GroupMember], routingTaskID: String?)

        var routingTaskID: String? {
            if case .routed(_, let taskID) = self { return taskID }
            return nil
        }
    }

    /// `routes_through_lead` and the planner's routing pick for one
    /// discussion. A lead whose `room.assignment` names nobody seated, or a
    /// router answer naming nobody seated, falls back as the host does, and
    /// so does a lead whose routing turn ended without one (discarded or
    /// superseded: `first_round_members`). Where the kept events can't say
    /// which settings were in force, it reads as unrouted: nothing claims a
    /// choice is being made.
    static func route(
        of discussion: GroupEvent, events: [GroupEvent], members: [GroupMember], context fallback: GroupRoomContext?
    ) -> DiscussionRoute {
        guard let context = contextInForce(at: discussion.seq, in: events, current: fallback),
              context.routing != .everyone, routesItself(discussion, events: events, members: members) else {
            return .unrouted
        }
        let discussionID = discussion.eventID
        switch context.routing {
        case .everyone:
            return .unrouted
        case .lead:
            guard let lead = member(withID: context.leadMemberID, in: members) else { return .unrouted }
            guard let assignment = events.first(where: {
                $0.kind == "room.assignment" && $0.payload["discussion_event_id"]?.stringValue == discussionID
            }) else {
                // The routing turn reads the room up to just before the
                // message (`seen_through_seq` one under it); the lead's own
                // answers read the message itself.
                let leadID = routingID(of: lead)
                if let ended = events.first(where: { event in
                    terminalKinds.contains(event.kind)
                        && event.payload["discussion_event_id"]?.stringValue == discussionID
                        && event.payload["member_id"]?.stringValue?.lowercased() == leadID
                        && HermesClient.exactIntValue(event.payload["round_index"]) == 0
                        && HermesClient.exactIntValue(event.payload["seen_through_seq"]) == discussion.seq - 1
                }) {
                    return .routed([lead], routingTaskID: ended.payload["task_id"]?.stringValue)
                }
                return .leadChoosing(lead)
            }
            let picked = memberIDs(assignment.payload["member_ids"], in: members)
            return .routed(picked.isEmpty ? [lead] : picked, routingTaskID: assignment.payload["task_id"]?.stringValue)
        case .auto:
            guard let routed = events.first(where: {
                $0.kind == "room.routed" && $0.payload["discussion_event_id"]?.stringValue == discussionID
            }) else { return .routerChoosing }
            let picked = memberIDs(routed.payload["member_ids"], in: members)
            let everyone = routed.payload["everyone"]?.boolValue == true || picked.isEmpty
            return .routed(everyone ? members : picked, routingTaskID: nil)
        }
    }

    /// A human message that opens a new thread and names nobody: no member
    /// handle, no @all/@everyone, not a scheduled job's post. A message
    /// whose thread is its own client event id (as Conduit's and Desktop's
    /// new messages are) opened it; any other is a reply unless the kept
    /// events reach the room's start and hold nothing earlier in its thread.
    private static func routesItself(_ discussion: GroupEvent, events: [GroupEvent], members: [GroupMember]) -> Bool {
        if discussion.actor.kind == "user",
           discussion.actor.id.hasPrefix("cron:") || discussion.actor.id.hasPrefix("cron-notice:") {
            return false
        }
        let text = discussion.payload["text"]?.stringValue ?? ""
        if mentionsAnyone(text, members: members) { return false }
        let threadID = discussion.threadID ?? ""
        if !threadID.isEmpty, GroupRoomOutbox.serverEventID(forClientEventID: threadID) == discussion.eventID {
            return true
        }
        let earlier = events.contains { event in
            event.seq < discussion.seq && event.isChatMessage && (event.threadID ?? "") == threadID
        }
        return !earlier && reachesRoomStart(events)
    }

    private static func mentionsAnyone(_ text: String, members: [GroupMember]) -> Bool {
        guard let regex = routingMentionRegex else { return false }
        let handles = Set(members.compactMap { $0.handle?.lowercased() }).union(["all", "everyone"])
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).contains { match in
            guard let tokenRange = Range(match.range(at: 1), in: text) else { return false }
            return handles.contains(text[tokenRange].lowercased())
        }
    }

    /// The seated members a payload's `member_ids` names, in roster order.
    static func memberIDs(_ value: AnyCodable?, in members: [GroupMember]) -> [GroupMember] {
        let ids = Set((value?.arrayValue ?? []).compactMap { $0.stringValue?.lowercased() })
        return members.filter { ids.contains(routingID(of: $0)) }
    }

    /// The room's settings in force before `seq` (the latest
    /// `room.context_set` under it), or nil when the kept events hold none.
    static func context(before seq: Int, in events: [GroupEvent]) -> GroupRoomContext? {
        events.last { $0.kind == "room.context_set" && $0.seq < seq }.map { GroupRoomContext(object: $0.payload) }
    }

    /// The settings a discussion opened under, as the host reads them
    /// (`room_context(before_seq)`): the latest `room.context_set` under its
    /// seq; the defaults when the kept events reach the room's start; the
    /// room's current settings when no change came after it either (any
    /// would be kept, since the discussion is). Nil when one came after it
    /// and the one before has left the kept events: unknown.
    static func contextInForce(at seq: Int, in events: [GroupEvent], current: GroupRoomContext?) -> GroupRoomContext? {
        if let before = context(before: seq, in: events) { return before }
        if reachesRoomStart(events) { return GroupRoomContext() }
        if events.contains(where: { $0.kind == "room.context_set" && $0.seq > seq }) { return nil }
        return current ?? GroupRoomContext()
    }

    /// A discussion's `room.continued` events, oldest first.
    private static func continuedEvents(of discussionID: String, in events: [GroupEvent]) -> [GroupEvent] {
        events.filter {
            $0.kind == "room.continued" && $0.payload["discussion_event_id"]?.stringValue == discussionID
        }
    }

    /// The `room.activity` events (`bounded`) whose discussion is paused at
    /// its cap and may be continued, by event id, with the discussion each
    /// continues and the grant the next Continue takes (`paused_discussion`).
    /// A Stop after the discussion's message, a newer message in its thread
    /// after the cap, or a Continue after it ends the pause.
    static func continuablePauses(events: [GroupEvent]) -> [String: (discussionEventID: String, grant: Int)] {
        var latestOutcome: [String: GroupEvent] = [:]
        var grants: [String: Int] = [:]
        for event in events {
            guard let discussionID = event.payload["discussion_event_id"]?.stringValue else { continue }
            if event.kind == "room.continued" {
                grants[discussionID, default: 0] += 1
                latestOutcome.removeValue(forKey: discussionID)
            } else if event.kind == "room.activity" {
                latestOutcome[discussionID] = event
            }
        }
        var pauses: [String: (discussionEventID: String, grant: Int)] = [:]
        let complete = reachesRoomStart(events)
        for (discussionID, bounded) in latestOutcome where roomActivityOutcome(bounded) == .bounded {
            // Its Continues all follow its message: with the message kept,
            // they're all counted. Without it, the count is unknown.
            guard let sourceSeq = events.first(where: { $0.eventID == discussionID })?.seq
                ?? (complete ? bounded.seq : nil) else { continue }
            let threadID = bounded.threadID
            let ended = events.contains { event in
                (event.kind == "room.stop_requested" && event.seq > sourceSeq)
                    || (event.seq > bounded.seq && event.isUserMessage && event.threadID == threadID)
            }
            if !ended { pauses[bounded.id] = (discussionID, (grants[discussionID] ?? 0) + 1) }
        }
        return pauses
    }

    /// Oldest latest-per-thread user message not stopped and not yet
    /// settled or bounded (`_pending_discussion`). A `room.continued`
    /// reopens a discussion its earlier activity completed.
    private static func pendingDiscussion(_ events: [GroupEvent]) -> GroupEvent? {
        let stoppedThrough = events.filter { $0.kind == "room.stop_requested" }.map(\.seq).max() ?? 0
        var continuedAt: [String: Int] = [:]
        for event in events where event.kind == "room.continued" {
            if let id = event.payload["discussion_event_id"]?.stringValue { continuedAt[id] = event.seq }
        }
        let completed = Set(events.compactMap { event -> String? in
            guard event.kind == "room.activity",
                  let status = event.payload["status"]?.stringValue,
                  status == "settled" || status == "bounded",
                  let id = event.payload["discussion_event_id"]?.stringValue,
                  event.seq > continuedAt[id, default: 0] else { return nil }
            return id
        })
        var latestByThread: [String: GroupEvent] = [:]
        for event in events where event.isUserMessage {
            let thread = event.threadID ?? ""
            if let existing = latestByThread[thread], existing.seq > event.seq { continue }
            latestByThread[thread] = event
        }
        return latestByThread.values
            .sorted { $0.seq < $1.seq }
            .first { $0.seq > stoppedThrough && !completed.contains($0.eventID) }
    }

    /// `resolve_mentions`: exact handle match against the frozen roster;
    /// `@all`/`@everyone`, or no mention at all when `defaultAll`, is everyone.
    static func resolveMentions(in texts: [String], members: [GroupMember], defaultAll: Bool) -> [GroupMember] {
        let handles = Set(members.compactMap { $0.handle?.lowercased() })
        var mentioned = Set<String>()
        var everyone = false
        if let regex = routingMentionRegex {
            for text in texts {
                let range = NSRange(text.startIndex..., in: text)
                for match in regex.matches(in: text, range: range) {
                    guard let tokenRange = Range(match.range(at: 1), in: text) else { continue }
                    let handle = text[tokenRange].lowercased()
                    if handle == "all" || handle == "everyone" {
                        everyone = true
                    } else if handles.contains(handle) {
                        mentioned.insert(handle)
                    }
                }
            }
        }
        if everyone || (defaultAll && mentioned.isEmpty) { return members }
        return members.filter { mentioned.contains($0.handle?.lowercased() ?? "") }
    }

    /// `_unaddressed_member_mentions`: peers a member cited and who have not
    /// posted since.
    private static func unaddressedMentions(_ messages: [GroupEvent], members: [GroupMember]) -> [GroupMember] {
        var citedAt: [String: Int] = [:]
        var lastPostAt: [String: Int] = [:]
        for event in messages where event.isMemberMessage {
            let speaker = event.payload["member_id"]?.stringValue?.lowercased() ?? ""
            lastPostAt[speaker] = event.seq
            let cited = resolveMentions(
                in: [event.payload["text"]?.stringValue ?? ""], members: members, defaultAll: false
            )
            for member in cited where routingID(of: member) != speaker {
                citedAt[routingID(of: member)] = event.seq
            }
        }
        return members.filter { member in
            let id = routingID(of: member)
            guard let cited = citedAt[id] else { return false }
            return (lastPostAt[id] ?? 0) <= cited
        }
    }

    private static func rotate(_ members: [GroupMember], by round: Int) -> [GroupMember] {
        guard !members.isEmpty else { return members }
        let shift = round % members.count
        return Array(members[shift...] + members[..<shift])
    }

    /// The id the gateway stamps on turn payloads (`member_id`), lowercased:
    /// every comparison against a payload id folds case.
    private static func routingID(of member: GroupMember) -> String {
        (member.memberID ?? member.identityKey).lowercased()
    }

    /// The member a driver id names: its member id first, then its profile.
    static func member(withID id: String, in members: [GroupMember]) -> GroupMember? {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return members.first(where: { routingID(of: $0) == id })
            ?? members.first(where: { $0.profile?.caseInsensitiveCompare(id) == .orderedSame })
    }

    /// The roster bot a room member is: by profile, else (a Desktop group's
    /// member, which has none) by name. A member on another Hermes is
    /// never one of yours, whatever its profile is called there.
    static func rosterBot(for member: GroupMember?, name: String, in roster: [BotProfile]) -> BotProfile? {
        if member?.isPeer == true { return nil }
        if let profile = member?.profile?.trimmingCharacters(in: .whitespacesAndNewlines), !profile.isEmpty,
           let bot = roster.first(where: { $0.name == profile }) {
            return bot
        }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return nil }
        // The id first, then a bot's own name over another's id capitalized.
        return roster.first { $0.name == label }
            ?? roster.first { $0.displayLabel == label && $0.displayLabel.lowercased() != $0.name.lowercased() }
            ?? roster.first { $0.displayLabel == label }
    }

    /// The member the gateway's live turns put first, as Hermes Desktop
    /// reads them: a running (or stopping) turn's, else the first queued
    /// one's. An id the room doesn't seat, and a status this build doesn't
    /// know, are skipped.
    static func liveMember(_ activity: [GroupMemberActivity], members: [GroupMember]) -> GroupMember? {
        let ranked = activity.filter(\.isWorking) + activity.filter(\.isQueued)
        for task in ranked {
            if let member = member(withID: task.memberID, in: members) { return member }
        }
        return nil
    }
}

/// What Disband's confirmation says. In a room with a member from another
/// installation the room ends for everyone, the plugin deletes your agents'
/// hidden sessions for it, and agents on other people's Hermes keep theirs
/// (notifier 0.81, Eric 2026-10-26). A room of only your own agents ends
/// whole. A host set to keep a disbanded room's sessions (`chatsKept`, the
/// plugin's `room_chats_kept`, notifier #443) keeps them in either room.
enum GroupRoomDisband {
    static func warning(members: [GroupMember], chatsKept: Bool = false, ownHermes: Bool = false) -> String {
        let withPeers = members.contains(where: \.isPeer)
        // Every Hermes is yours: each keeps or deletes its own bots' sessions.
        if withPeers, ownHermes {
            return chatsKept
                ? AppLocalization.string(
                    "The room ends. This Hermes is set to keep its bots' sessions for it, and your other Hermes keeps its bots' sessions. This cannot be undone.", table: .rooms)
                : AppLocalization.string(
                    "The room ends, and this Hermes deletes its bots' sessions for it. Your other Hermes keeps its bots' sessions. This cannot be undone.", table: .rooms)
        }
        switch (withPeers, chatsKept) {
        case (true, false):
            return AppLocalization.string(
                "The room ends for everyone, and your agents' sessions for it are deleted. Agents on other people's Hermes keep theirs. This cannot be undone.", table: .rooms
            )
        case (true, true):
            return AppLocalization.string(
                "The room ends for everyone. Your Hermes is set to keep your agents' sessions for it, and agents on other people's Hermes keep theirs. This cannot be undone."
            )
        case (false, false):
            return AppLocalization.string(
                "The room, its history, and every member's session end permanently. This cannot be undone."
            )
        case (false, true):
            return AppLocalization.string(
                "The room and its history end permanently. Your Hermes is set to keep its members' sessions. This cannot be undone."
            )
        }
    }
}

// MARK: - Composer @mention picker

/// The `@query` being typed at the end of a composer draft, and the members
/// or bots it could complete to. Pure so both composers share one rule.
enum MentionAutocomplete {
    struct Candidate: Equatable, Identifiable {
        /// The tag inserted after `@`.
        let tag: String
        let title: String

        var id: String { tag }
    }

    private static let asciiAlphanumerics = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    )
    private static let asciiTagScalars = asciiAlphanumerics.union(CharacterSet(charactersIn: "._:-"))

    /// The partial tag after a trailing `@` that starts the draft or follows
    /// whitespace, lowercased; nil when the draft does not end in one. A bare
    /// `@` yields "".
    static func activeQuery(in text: String) -> String? {
        guard let at = text.lastIndex(of: "@") else { return nil }
        if at > text.startIndex {
            let before = text[text.index(before: at)]
            guard before.isWhitespace else { return nil }
        }
        let query = text[text.index(after: at)...]
        // Same shape as the gateway's mention pattern: ASCII, leading alphanumeric.
        if let first = query.unicodeScalars.first {
            guard asciiAlphanumerics.contains(first) else { return nil }
        }
        guard query.unicodeScalars.allSatisfy({ asciiTagScalars.contains($0) }) else { return nil }
        return query.lowercased()
    }

    /// Candidates whose tag or title starts with `query` (or has a word
    /// that does), in the given order.
    static func filter(_ candidates: [Candidate], query: String) -> [Candidate] {
        guard !query.isEmpty else { return candidates }
        return candidates.filter { candidate in
            if candidate.tag.lowercased().hasPrefix(query) { return true }
            return candidate.title.lowercased()
                .split(whereSeparator: { $0.isWhitespace })
                .contains { $0.hasPrefix(query) }
        }
    }

    /// The draft with its trailing `@query` replaced by `@tag `.
    static func completing(_ text: String, with candidate: Candidate) -> String {
        guard activeQuery(in: text) != nil, let at = text.lastIndex(of: "@") else { return text }
        return String(text[..<at]) + "@" + candidate.tag + " "
    }

    /// The draft with `@tag ` added at its end, for a pick from a menu
    /// rather than a typed `@`: a trailing `@query` is completed, otherwise
    /// the tag is spaced off whatever the draft ends with.
    static func inserting(_ text: String, with candidate: Candidate) -> String {
        if activeQuery(in: text) != nil { return completing(text, with: candidate) }
        let separator = text.isEmpty || text.last?.isWhitespace == true ? "" : " "
        return text + separator + "@" + candidate.tag + " "
    }

    /// Room members, then `@all`. Members without a handle cannot be routed
    /// and are left out, as are those out of a room over Links: the home
    /// cut off their route.
    static func roomCandidates(_ members: [GroupMember]) -> [Candidate] {
        // A member handle can never shadow the broadcast tags or the human
        // handoff (the create path reserves the same set).
        var seen: Set<String> = ["all", "everyone", "user"]
        var result: [Candidate] = []
        for member in members where member.out == nil {
            guard let handle = member.handle?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !handle.isEmpty, seen.insert(handle.lowercased()).inserted else { continue }
            result.append(Candidate(tag: handle, title: GroupRoomTurns.displayName(of: member)))
        }
        result.append(Candidate(tag: "all", title: AppLocalization.string("Everyone", table: .rooms)))
        return result
    }

    /// Bot Mode roster bots other than the one listening, tagged the way
    /// the composer middleware resolves them.
    /// A tag two bots can claim is ambiguous to the middleware, which then
    /// resolves it for neither, so the picker falls back to the bot's
    /// profile handle, or leaves the bot out when that collides too. Hidden
    /// bots still claim their forms there, so they count here as well.
    static func botCandidates(_ roster: [BotProfile], activeProfileName: String?) -> [Candidate] {
        let active = activeProfileName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let others = roster.filter {
            active.isEmpty || $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(active) != .orderedSame
        }
        var claims: [String: Int] = [:]
        for bot in others {
            for form in BotMentions.resolvableForms(of: bot) { claims[form, default: 0] += 1 }
        }
        var seen = Set<String>()
        return others.compactMap { bot in
            guard !bot.isHiddenByMeta else { return nil }
            let tag = [BotMentions.mentionTag(for: bot), BotMentions.handle(for: bot)]
                .first { claims[$0.lowercased(), default: 0] == 1 }
            guard let tag, seen.insert(tag.lowercased()).inserted else { return nil }
            return Candidate(tag: tag, title: bot.displayLabel)
        }
    }
}

// MARK: - Desktop-synced group chats

/// A Group Chat created in Hermes Desktop. Desktop rooms are NOT hosted
/// rooms: Desktop orchestrates every round client-side and never calls
/// `groups.create`, so `groups.list` cannot see them. What reaches the
/// gateway is Desktop's bounded cross-client projection, stored under the
/// `default` profile's `ui_meta['hermes-bots-groups']` (upstream
/// `apps/desktop/src/plugins/hermes-bots/group-chat.ts`,
/// `groupChatSyncSnapshot`). The projection carries the room identity,
/// members, and the latest compacted messages — enough to list and read the
/// room, not to drive its rounds, so this client presents it read-only.
struct DesktopGroupChat: Equatable, Identifiable, Codable {
    struct Member: Equatable, Codable {
        let name: String
        let handle: String?
    }

    struct Message: Equatable, Identifiable, Codable {
        let id: String
        /// `from.kind == "member"`; everything else is the human.
        let isMember: Bool
        let speaker: String
        let text: String
        /// Seconds since 1970 (the projection stores milliseconds).
        let timestamp: Double?
        /// The projection cut `text` to its sync budget.
        let truncated: Bool
    }

    /// The projection's durable room key: `id:<roomId>` for current rooms,
    /// `name:<name>` for legacy ones.
    let key: String
    let name: String
    let members: [Member]
    let messages: [Message]
    /// At least this many earlier entries exist that the projection omits.
    let omitted: Int
    /// The gateway room this group is, when Desktop recorded one.
    var roomID: String? = nil
    /// The group's picture as Desktop synced it (PNG or JPEG bytes). Desktop
    /// leaves it out when the group's sync is near its size cap.
    var imageData: Data? = nil

    var id: String { key }

    /// The copy the Bots list keeps names the room key `identity`: the
    /// kept answers leave out any field named like a key.
    private enum CodingKeys: String, CodingKey {
        case key = "identity", name, members, messages, omitted, roomID, imageData
    }

    /// The members as room members, for the shared avatar and mention views:
    /// a display name and, on current Desktop builds, the room handle.
    var groupMembers: [GroupMember] {
        members.map {
            GroupMember(memberID: nil, profile: nil, handle: $0.handle, displayName: $0.name, target: nil, extra: [:])
        }
    }
    var lastActivity: Double { messages.last?.timestamp ?? 0 }

    /// The same room as `other`: by its id when it has one (a key can be
    /// reused by another room), else by its key.
    func isSameRoom(as other: DesktopGroupChat) -> Bool {
        if let id = other.roomIdentity { return roomIdentity == id }
        return key == other.key
    }

    /// Its `roomId`, else the id its v3 `id:` key names, trimmed as
    /// `DesktopGroupChatDecoder.removing` trims it.
    var roomIdentity: String? {
        if let roomID, !roomID.isEmpty { return roomID }
        guard key.hasPrefix("id:") else { return nil }
        let id = String(key.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }
}

enum DesktopGroupChatDecoder {
    /// The `ui_meta` key Desktop publishes the projection under.
    static let metaKey = "hermes-bots-groups"
    /// Desktop publishes to (and reads from) the `default` profile only.
    static let profileName = "default"

    /// The projection from a `profiles.list` answer's rows. Absent, empty,
    /// or malformed projections decode to no rooms — never an error.
    static func decode(profileRows rows: [AnyCodable]) -> [DesktopGroupChat] {
        let row = rows.first { $0.objectValue?["name"]?.stringValue == profileName }
        return decode(snapshot: row?.objectValue?["ui_meta"]?.objectValue?[metaKey])
    }

    /// Normalizes every historical envelope (v1 wall-clock tombstones, v2
    /// name-keyed rooms, v3 room-keyed rooms) the way upstream's
    /// `normalizeGroupChatSyncSnapshot` does, then applies its tombstone
    /// rules: an `id:` tombstone is final; a `name:` tombstone hides the room
    /// only while its revision is at least the room's.
    static func decode(snapshot: AnyCodable?) -> [DesktopGroupChat] {
        guard let object = snapshot?.objectValue else { return [] }
        let version = object["version"]?.doubleValue ?? 0
        let rawRooms = object["rooms"]?.objectValue ?? [:]
        let rawDeleted = object["deleted"]?.objectValue ?? [:]

        var deleted: [String: Double] = [:]
        for (key, value) in rawDeleted {
            let revision = max(0, value.doubleValue ?? 0)
            if version >= 3 {
                deleted[key] = revision
            } else {
                // v1 tombstones carried wall-clock ms, never a revision.
                deleted["name:\(key)"] = version >= 2 ? revision : 0
            }
        }

        var rooms: [DesktopGroupChat] = []
        for (rawKey, value) in rawRooms {
            guard let room = value.objectValue,
                  let log = room["log"]?.arrayValue else { continue }
            let key = version >= 3 ? rawKey : "name:\(rawKey)"
            let roomID = room["roomId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let idKey = roomID.isEmpty ? (key.hasPrefix("id:") ? key : nil) : "id:\(roomID)"
            if let idKey, deleted[idKey] != nil { continue }
            if key.hasPrefix("name:"), let tombstone = deleted[key],
               tombstone >= max(0, room["revision"]?.doubleValue ?? 0) { continue }

            let fallbackName: String = {
                if key.hasPrefix("name:") { return String(key.dropFirst(5)) }
                return key
            }()
            let rawName = room["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let members = (room["members"]?.arrayValue ?? []).compactMap { member -> DesktopGroupChat.Member? in
                guard let fields = member.objectValue,
                      let name = fields["name"]?.stringValue, !name.isEmpty else { return nil }
                return DesktopGroupChat.Member(name: name, handle: fields["handle"]?.stringValue)
            }
            let messages = log.enumerated().compactMap { index, entry -> DesktopGroupChat.Message? in
                guard let fields = entry.objectValue else { return nil }
                let from = fields["from"]?.objectValue ?? [:]
                let isMember = from["kind"]?.stringValue == "member"
                let speaker = from["name"]?.stringValue ?? ""
                let at = fields["at"]?.doubleValue ?? 0
                return DesktopGroupChat.Message(
                    id: fields["id"]?.stringValue ?? "entry-\(index)",
                    isMember: isMember,
                    speaker: speaker,
                    text: fields["text"]?.stringValue ?? "",
                    timestamp: at > 0 ? at / 1000 : nil,
                    truncated: fields["truncated"]?.boolValue ?? false
                )
            }
            rooms.append(DesktopGroupChat(
                key: key,
                name: rawName.isEmpty ? fallbackName : rawName,
                members: members,
                messages: messages,
                omitted: max(0, HermesClient.exactIntValue(room["omitted"]) ?? 0),
                roomID: roomID.isEmpty ? nil : roomID,
                imageData: room["image"]?.stringValue.flatMap(GroupRoomPictures.imageData(fromDataURL:))
            ))
        }
        // Most recently active first; the key breaks ties deterministically.
        return rooms.sorted { lhs, rhs in
            if lhs.lastActivity != rhs.lastActivity { return lhs.lastActivity > rhs.lastActivity }
            return lhs.key < rhs.key
        }
    }
}

extension DesktopGroupChatDecoder {
    /// The projection with the room `key` names taken out of `rooms` and
    /// tombstoned in `deleted`, in the envelope's own version, so Hermes
    /// Desktop drops it too on its next sync rather than writing it back:
    /// v3 tombstones its room key (and `id:<roomId>`, which is final) at
    /// the room's revision, v2 its name at that revision, v1 its name at
    /// the wall-clock milliseconds v1 used. Every other room and field is
    /// kept as it is. Nil when the projection no longer holds the room.
    /// A room re-keyed since the list was read (Desktop's v2-to-v3 move,
    /// or a name-keyed room that gained its `roomId`) is found by `roomID`
    /// instead, so it isn't reported gone while it stays.
    static func removing(key: String, roomID: String? = nil, from snapshot: AnyCodable?, now: Date = Date()) -> [String: Any]? {
        guard let object = snapshot?.objectValue else { return nil }
        let version = object["version"]?.doubleValue ?? 0
        var rooms = object["rooms"]?.objectValue ?? [:]
        var rawKey = version >= 3 ? key : (key.hasPrefix("name:") ? String(key.dropFirst(5)) : key)
        // The room's id wins over the key: a stale key may now name
        // another room, which must not be the one removed.
        let wantedID = roomID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !wantedID.isEmpty {
            func id(of key: String) -> String {
                guard rooms[key] != nil else { return "" }
                let own = rooms[key]?.objectValue?["roomId"]?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !own.isEmpty { return own }
                return version >= 3 && key.hasPrefix("id:")
                    ? String(key.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            }
            if id(of: rawKey) != wantedID {
                guard let moved = rooms.keys.sorted().first(where: { id(of: $0) == wantedID }) else { return nil }
                rawKey = moved
            }
        }
        guard let room = rooms.removeValue(forKey: rawKey)?.objectValue else { return nil }

        var deleted = object["deleted"]?.objectValue ?? [:]
        let revision = max(0, room["revision"]?.doubleValue ?? 0)
        func tombstone(_ tombstoneKey: String, at value: Double) {
            let kept = deleted[tombstoneKey]?.doubleValue ?? 0
            deleted[tombstoneKey] = .number(max(kept, value))
        }
        if version >= 3 {
            tombstone(rawKey, at: revision)
            let roomID = room["roomId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !roomID.isEmpty { tombstone("id:\(roomID)", at: revision) }
        } else if version >= 2 {
            tombstone(rawKey, at: revision)
        } else {
            tombstone(rawKey, at: (now.timeIntervalSince1970 * 1000).rounded())
        }

        var envelope = object
        envelope["rooms"] = .object(rooms)
        envelope["deleted"] = .object(deleted)
        return AnyCodable.object(envelope).anyValue as? [String: Any]
    }
}

/// How many bots a hosted room holds (New Group Chat's "Members (2–6)").
enum GroupRoomLimits {
    static let maxMembers = 6
}
