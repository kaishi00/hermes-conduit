//
//  HermesClient.swift
//  Conduit
//
//  JSON-RPC over WebSocket client for the Hermes gateway.
//
//  ARCHITECTURE NOTE:
//  This client is deliberately thin — it only handles WebSocket transport
//  and JSON-RPC request/response correlation. ALL session state, busy state,
//  and reconnection logic lives in AppState.swift's syncSession().
//
//  The client reports stream events via onEvent callback and disconnects
//  via onDisconnected callback. AppState decides what to do with them.
//
//  LESSONS FROM RN BUILDS 17-30:
//  - `session.resume.running` and `session.info.running` are authoritative
//    turn state. Missing `running` means the gateway is too old for safe chat
//    controls.
//  - Use resumed.messages from session.resume RPC, including any in-flight
//    transcript state, rather than deriving liveness from message roles.
//    Since the compact resume (issue #106) the default openSession suppresses
//    that transcript (omit_messages) and AppState hydrates the persisted rows
//    over REST; openSessionLegacy is the variant whose response still carries
//    the messages.
//  - Do NOT merge gateway RPC session.list into the UI list — it reads from
//    the main DB containing ALL profiles. Use profile-scoped endpoint only.
//

import Foundation
import Combine
import os
import UniformTypeIdentifiers

// MARK: - JSON-RPC Types

private struct JsonRpcRequest: Encodable {
    let jsonrpc = "2.0"
    let id: Int
    let method: String
    let params: [String: AnyCodable]?
}

/// A JSON-RPC `id` as it appears on an inbound frame. Responses to this
/// client's own requests echo its integer ids; server→client requests
/// (`tui_gateway/server_requests.py`) carry string ids (`srq-<hex>`), so a
/// string id must decode instead of dropping the whole frame.
private enum JsonRpcID: Decodable, Equatable, Sendable {
    case int(Int)
    case string(String)
    /// Any other scalar (JSON-RPC forbids them): decoded so the rest of the
    /// frame is not lost. It never matches a request of ours and is never
    /// answered (requests need a string id).
    case other

    /// From a `JSONSerialization` value. Nil for an absent or null id, as
    /// the Decodable path reads it.
    init?(jsonObject value: Any?) {
        guard let value, !(value is NSNull) else { return nil }
        switch value {
        case let string as String:
            self = .string(string)
        case let number as NSNumber where !AnyCodable.isBoolean(number):
            let int = number.intValue
            self = Double(int) == number.doubleValue ? .int(int) : .other
        default:
            self = .other
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            self = .other
        }
    }

    /// The id exactly as it must be echoed back in a response frame.
    var wireValue: Any {
        switch self {
        case .int(let value): return value
        case .string(let value): return value
        case .other: return NSNull()
        }
    }
}

/// First-caller-wins latch for racing a completion handler against a
/// deadline; exactly one side resumes the continuation.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

private struct JsonRpcResponse: Decodable, Sendable {
    let id: JsonRpcID?
    let result: AnyCodable?
    let error: RpcError?
    let method: String?
    let params: AnyCodable?

    /// Reads an inbound frame with `JSONSerialization`. `JSONDecoder` finds
    /// each `AnyCodable` value's type by trying to decode it as every type
    /// in turn, and on the main actor that cost a frame's worth of time for
    /// a large tool result, even one from a chat in the background. Nil for
    /// anything the Decodable path would refuse.
    init?(frame data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        var method: String?
        if let value = object["method"], !(value is NSNull) {
            guard let string = value as? String else { return nil }
            method = string
        }
        var error: RpcError?
        if let value = object["error"], !(value is NSNull) {
            guard let fields = value as? [String: Any],
                  let parsed = RpcError(jsonObject: fields) else { return nil }
            error = parsed
        }
        self.id = JsonRpcID(jsonObject: object["id"])
        self.result = AnyCodable(optionalJSONObject: object["result"])
        self.error = error
        self.method = method
        self.params = AnyCodable(optionalJSONObject: object["params"])
    }
}

/// An inbound frame, read and (for a stream event) parsed in one place, so
/// a large one can be done off the main actor. Immutable once built, and
/// handed to the main actor once.
///
/// `@unchecked` holds only while everything reachable from `StreamEvent` is
/// an immutable value, and while `StreamEventParser.parse` and what it calls
/// touch no shared mutable state (no shared formatters or caches, nothing
/// main-actor bound): it runs off the main actor for large frames.
private struct DecodedFrame: @unchecked Sendable {
    let response: JsonRpcResponse?
    /// The parsed stream event, for an `event` notification.
    let event: StreamEvent?
    /// A `message.complete` that ended its turn on an error: the error
    /// card's facts (TurnFailure), delivered beside the event.
    let turnFailure: TurnFailure?
    let byteCount: Int

    init(_ data: Data) {
        let response = JsonRpcResponse(frame: data)
        self.response = response
        if response?.method == "event", let params = response?.params {
            event = StreamEventParser.parse(params: params)
            turnFailure = StreamEventParser.turnFailure(params: params)
        } else {
            event = nil
            turnFailure = nil
        }
        byteCount = data.count
    }
}

struct RpcError: Decodable, Error, LocalizedError, Sendable {
    let code: Int?
    let message: String
    /// Machine-readable refusal reason from the error's `data.reason`
    /// (Hermes' contract; the message is for people), e.g.
    /// `SESSION_NOT_OWNED` on a `prompt.submit` 4090.
    var reason: String? = nil
    /// Hermes' one-line explanation from `data.detail`, e.g. what to use
    /// instead of a command `slash.exec` refuses.
    var detail: String? = nil
    /// The keys the session authority's contract check named in
    /// `data.fields` (unknown or missing ones), e.g. `["cols", "source"]`.
    var fields: [String]? = nil
    /// The session's current fences, which the session authority sends
    /// with a `revision_conflict` so the client can retry once without a
    /// read (`data.revision`, `data.execution_generation`).
    var revision: Int? = nil
    var executionGeneration: Int? = nil
    /// The request Hermes refused, set when its answer comes back.
    var method: String? = nil

    /// A bare refusal token ("invalid_params") tells nobody what failed,
    /// so the text names the request and the keys Hermes named (#1618).
    /// Hermes' own sentences ("session not found") are shown as they are.
    /// A profile the gateway doesn't serve says what to do about it
    /// (issue 5233: one gateway per profile).
    var errorDescription: String? {
        if isProfileMismatch {
            return AppLocalization.string("This connection’s gateway doesn’t serve this profile. Run hermes gateway migrate --multiplex on the host to serve every profile from one gateway, or add this profile’s own dashboard.", table: .connection)
        }
        guard let method, !message.contains(" ") else { return message }
        let named = ([message] + (fields ?? [])).joined(separator: ", ")
        return AppLocalization.string("Hermes refused \(method) (\(named))", table: .connection)
    }

    /// The gateway doesn't serve the profile the request named.
    var isProfileMismatch: Bool { message == "profile_mismatch" }

    /// Hermes refused the send because another live surface (Hermes
    /// Desktop, a terminal) owns this chat.
    var isSessionNotOwned: Bool { reason == "SESSION_NOT_OWNED" }

    /// The session authority takes a turn only from a connection that has
    /// opened the chat (`session.resume`); one that hasn't (a new socket
    /// after a reconnect) is refused `permission_denied`, which Hermes
    /// 0.23.6 logs as `field=subscription detail=resume required`.
    /// Nothing was admitted, so the send can go again once this socket has
    /// resumed the chat (notifier issue 1433).
    var asksForResume: Bool { (reason ?? message) == "permission_denied" }

    /// Hermes' contract check refused a key this gateway doesn't know
    /// (`4000 invalid params for <method>: <key>: Extra inputs are not
    /// permitted`), or the session authority's contract check did (`4001`,
    /// reason `invalid_params`, the key in `data.fields`). Nothing ran, so the
    /// request is safe to resend without it.
    func refusesUnknownParam(_ key: String) -> Bool {
        if code == 4001, reason == "invalid_params" { return fields?.contains(key) ?? false }
        return code == 4000 && message.contains("invalid params") && message.contains(key)
    }
    /// The session authority refused a request's shape before running it:
    /// its contract check (`invalid_params`), a verb it doesn't have
    /// (-32601), or the dashboard's own contract form. What a request built
    /// before the ready goes again for; any other refusal stands.
    var refusesShape: Bool {
        (code == 4001 && reason == "invalid_params")
            || code == HermesClient.methodNotFoundCode
            || (code == 4000 && message.contains("invalid params"))
    }
}

extension RpcError {
    private enum CodingKeys: String, CodingKey { case code, message, data }

    /// From a `JSONSerialization` object, refusing what `init(from:)` does.
    fileprivate init?(jsonObject object: [String: Any]) {
        guard let message = object["message"] as? String else { return nil }
        var code: Int?
        if let value = object["code"], !(value is NSNull) {
            guard let number = value as? NSNumber, !AnyCodable.isBoolean(number),
                  Double(number.intValue) == number.doubleValue else { return nil }
            code = number.intValue
        }
        let data = AnyCodable(optionalJSONObject: object["data"])
        self.init(code: code, message: message, data: data?.objectValue)
    }

    /// `data`'s reason, detail, fields and fences.
    private init(code: Int?, message: String, data: [String: AnyCodable]?) {
        self.init(
            code: code,
            message: message,
            reason: data?["reason"]?.stringValue,
            detail: data?["detail"]?.stringValue,
            fields: data?["fields"]?.arrayValue?.compactMap(\.stringValue),
            revision: HermesClient.exactIntValue(data?["revision"]),
            executionGeneration: HermesClient.exactIntValue(data?["execution_generation"])
        )
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let data = try? container.decodeIfPresent(AnyCodable.self, forKey: .data)
        self.init(
            code: try container.decodeIfPresent(Int.self, forKey: .code),
            message: try container.decode(String.self, forKey: .message),
            data: data?.objectValue
        )
    }
}

// Type-erased Codable for dynamic JSON
enum AnyCodable: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([AnyCodable])
    case object([String: AnyCodable])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        // Each miss below throws and builds an error, so the common kinds go
        // first. JSONDecoder never reads a number or a bool as a string, or
        // the reverse, so the order doesn't change any value.
        if container.decodeNil() {
            self = .null
        } else if let v = try? container.decode(String.self) {
            self = .string(v)
        } else if let v = try? container.decode([String: AnyCodable].self) {
            self = .object(v)
        } else if let v = try? container.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? container.decode(Double.self) {
            self = .number(v)
        } else if let v = try? container.decode([AnyCodable].self) {
            self = .array(v)
        } else {
            self = .null
        }
    }

    /// From a `JSONSerialization` value.
    init(jsonObject value: Any) {
        switch value {
        case let string as String:
            self = .string(string)
        case let number as NSNumber:
            self = Self.isBoolean(number) ? .bool(number.boolValue) : .number(number.doubleValue)
        case let object as [String: Any]:
            self = .object(object.mapValues(AnyCodable.init(jsonObject:)))
        case let array as [Any]:
            self = .array(array.map(AnyCodable.init(jsonObject:)))
        default:
            self = .null
        }
    }

    /// Nil for an absent or null value, as `decodeIfPresent` reads it.
    init?(optionalJSONObject value: Any?) {
        guard let value, !(value is NSNull) else { return nil }
        self.init(jsonObject: value)
    }

    /// `JSONSerialization` hands back true and false as NSNumber too.
    static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let v):
            try container.encode(v)
        case .number(let v):
            try container.encode(v)
        case .string(let v):
            try container.encode(v)
        case .array(let v):
            try container.encode(v)
        case .object(let v):
            try container.encode(v)
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    /// Renders any AnyCodable type as a display string, not just raw strings.
    /// Tool input/output from the gateway often arrives as JSON objects/arrays.
    var descriptiveStringValue: String? {
        switch self {
        case .string(let s): return s
        case .null: return nil
        case .bool(let b): return String(b)
        case .number(let n): return String(n)
        case .array, .object:
            // Serialize complex types to pretty JSON
            if let data = try? JSONEncoder().encode(self),
               let json = String(data: data, encoding: .utf8) {
                return json
            }
            return nil
        }
    }

    /// The number truncated toward zero, or nil when it isn't one or lies
    /// outside `Int`'s range: `Int(Double)` traps on NaN, infinity and
    /// out-of-range values, and gateway payloads can carry any JSON number.
    var intValue: Int? {
        guard case .number(let n) = self,
              n.isFinite,
              n >= -9_223_372_036_854_775_808.0, // Int.min == -2^63, exact as Double
              n < 9_223_372_036_854_775_808.0    // 2^63 itself already overflows
        else { return nil }
        return Int(n)
    }

    var doubleValue: Double? {
        if case .number(let n) = self { return n }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var arrayValue: [AnyCodable]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var objectValue: [String: AnyCodable]? {
        if case .object(let o) = self { return o }
        return nil
    }

    // Deep conversion to native Swift types
    var anyValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .number(let v): return v
        case .string(let v): return v
        case .array(let v): return v.map { $0.anyValue }
        case .object(let v): return v.mapValues { $0.anyValue }
        }
    }
}

// MARK: - Stream Events

/// Which row a `message.react` call addresses.
enum MessageReactionTarget: Equatable {
    case row(Int)
    /// The newest persisted row of this role (`"assistant"` or `"user"`).
    case newest(role: String)
}

struct MessageReactionResult: Equatable {
    let rowId: Int
    let reactions: [MessageReaction]
}

enum StreamEvent {
    case messageStart(sessionId: String)
    case messageDelta(sessionId: String, text: String)
    case reasoningDelta(sessionId: String, text: String)
    /// `alreadyShown`: Hermes says the final text is one this turn already
    /// delivered as `message.interim` (`response_previewed` /
    /// `response_reused`), so it adds no new text.
    case messageComplete(sessionId: String, messageId: String?, content: String?, reasoning: String?, alreadyShown: Bool = false)
    /// A message waiting in the chat's queue was taken back and won't run
    /// (StreamEventParser.isWithdrawnFromQueue). No turn's end: only a
    /// call's request that is that very message hears of it.
    case queuedMessageWithdrawn(sessionId: String, admissionID: String)
    /// A background job can resume without another tool.start. This is not
    /// a chat card verdict: the authority doesn't broadcast the user's choice.
    case jobPromptClosed(sessionId: String, requestID: String, approval: Bool, continues: Bool?)
    case jobDenialPending(sessionId: String, requestID: String, pending: Bool)
    /// `message.interim`: assistant commentary (text beside tool calls, or an
    /// answer before a verification nudge) sealed as its own row.
    /// `alreadyStreamed` means its text already arrived as deltas.
    case messageInterim(sessionId: String, text: String, alreadyStreamed: Bool)
    /// The agent reacted to a message (its `react_to_message` tool). The
    /// reaction is already persisted; this only paints it now. `role` names
    /// the reacted row's role so a live row with no `rowId` yet can match.
    case messageReaction(sessionId: String, rowId: Int, reactions: [MessageReaction], role: String)
    case messageError(sessionId: String, message: String)
    /// `user.message`: a user message another client sent in the session,
    /// already stored as `rowId`.
    case userMessage(sessionId: String, rowId: Int?, text: String, origin: String?)
    /// `sessions.changed`: the stored session list moved (state.db), from
    /// any process: a turn run in the TUI or on another device, a rename,
    /// a deletion. Carries nothing; the catalog says what moved.
    case sessionsChanged
    case messageInterrupted(sessionId: String)
    case sessionBusy(sessionId: String, busy: Bool)
    case sessionInfo(sessionId: String, snapshot: SessionRuntimeSnapshot)
    case sessionTitle(runtimeSessionId: String, storedSessionId: String, title: String)
    /// `limit`: the longest the call can last, when its arguments say.
    case toolStart(sessionId: String, toolName: String, toolInput: String?, toolID: String? = nil, limit: ToolStepLimit? = nil)
    /// `tool.progress`: how far a running call says it is.
    case toolProgress(sessionId: String, toolID: String, progress: ToolStepProgress)
    case toolComplete(sessionId: String, toolName: String, toolOutput: String?, toolID: String? = nil)
    case reviewSummary(sessionId: String, activity: ReviewActivity)
    /// The complete normalized clarification — batch structure intact. The
    /// parser must not flatten `questions[]` back into scalar fields, or a
    /// parsed batch would be discarded at the AppState boundary.
    case clarify(sessionId: String, activity: ClarifyActivity)
    /// `clarify.expire { request_id }` (legacy, always a timeout) or a
    /// `request.cancel` for a clarify server request, carrying its `reason`
    /// (`timeout`, `interrupted`, `shutdown`, `session_closed`).
    case clarifyExpire(sessionId: String, requestId: String, reason: String? = nil)
    case approval(sessionId: String, activity: ApprovalActivity)
    /// A `sudo` / `secret` / `vault.*` input server request.
    case inputPrompt(sessionId: String, activity: InputPromptActivity)
    /// `request.cancel` for one of those: the gateway withdrew it, with its
    /// `reason` (`timeout`, `interrupted`, `shutdown`, `session_closed`).
    case inputPromptExpire(sessionId: String, requestId: String, reason: String? = nil)
    /// `connection.request` or `connection.update`: the connect card Hermes
    /// waits on, with the operation's whole snapshot (settled included).
    case connection(sessionId: String, activity: ConnectionActivity)
    /// `request.cancel` for an approval server request, translated to the
    /// approval queue id the card is keyed by. `resolved` means a choice was
    /// committed — by this device or another surface.
    case approvalWithdrawn(sessionId: String, requestId: String, reason: String)
    case contextUpdate(sessionId: String, percent: Double, used: Int, max: Int)
    /// `session.usage`: Hermes' usage tick, on each model call and each idle
    /// keep-alive. Its context window when it knows one, and what it says
    /// about the prompt cache's deadline (PromptCache.swift).
    case usageTick(sessionId: String, context: ContextReading?, promptCache: PromptCacheReading)
    case cwdUpdate(sessionId: String, cwd: String)
    case modelUpdate(sessionId: String, model: String, provider: String)
    case agentCount(sessionId: String, count: Int)
    case delegateAgent(sessionId: String, activity: DelegateAgentActivity)
    /// `status.update` — gateway lifecycle status for a session. Compaction
    /// edges drive the compression spinner/state; unrelated kinds are typed
    /// as `.other` so they can never masquerade as compaction events.
    case statusUpdate(sessionId: String, kind: StatusUpdateKind, text: String?)
    /// `background.complete` / `btw.complete`: a side agent's answer (or
    /// `error: …`), on the session that started it.
    case sideAgentComplete(sessionId: String, kind: SideAgentKind, taskId: String, text: String, question: String?)
    /// `session.control.update`: the session's goal, loop and heartbeat
    /// after a change, whichever client made it.
    case sessionControl(sessionId: String, snapshot: SessionControlSnapshot)
    /// `notification.show`: a notice Hermes shows in the chat (issue 4222).
    case notice(sessionId: String, notice: HermesNotice)
    /// `notification.clear`: the notice under `key` is over, in every chat
    /// when Hermes says the account recovered (`scope: account`).
    case noticeClear(sessionId: String, key: String, everyChat: Bool)
    case unparsed(payload: [String: Any])
}

/// Hermes' side agents. Each starts with its own RPC, which answers with a
/// task id at once; the answer comes later as its completion event.
enum SideAgentKind: Equatable {
    /// `/background`: a separate agent runs the prompt.
    case background
    /// `/btw`: a side question answered over a snapshot of the chat,
    /// leaving the conversation itself untouched.
    case btw

    var method: String { self == .btw ? "prompt.btw" : "prompt.background" }
}

/// `status.update` `payload.kind` values Hermes emits on the compression
/// lifecycle (verified against `tui_gateway/server.py::_status_update`):
/// `compacting` is active server-side compaction (auto-compaction progress
/// re-tagged from the generic "lifecycle" kind), and `compacted` is the
/// terminal completion edge (e.g. the compute-host late ack). The in-process
/// manual path uses unrelated kinds (`compressing`, then a bare `status`),
/// which land in `.other` together with every driver-specific string.
enum StatusUpdateKind: Equatable {
    case compacting
    case compacted
    case other(String)
}

/// Runtime fields returned by `session.resume` and `session.info`.
/// `running` is optional only so the client can identify an outdated gateway
/// and refuse to offer unreliable stop/steer controls.
struct SessionRuntimeSnapshot {
    let running: Bool?
    let status: String?
    let model: String?
    let provider: String?
    let cwd: String?
    let contextPercent: Double?
    let contextUsed: Int?
    let contextMax: Int?
    let activeAgents: Int?
    let reasoningEffort: String?
    let fast: Bool?
    /// The session's next-turn tier (`service_tier`), so Ultrafast reads
    /// apart from Fast.
    let serviceTier: String?
    /// Per-session approval bypass. This overrides the profile default while
    /// the conversation is active without changing `approvals.mode` itself.
    let yolo: Bool?
    let approvalsMode: String?
    let inflight: AnyCodable?
    let queued: AnyCodable?
    /// Authoritative still-pending clarification carried by `session.resume`
    /// (`pending_clarify`) — the same payload as the one-shot `clarify.request`
    /// plus any answers locked before the client detached. The one-shot event
    /// is not sufficient for restore: it may have fired while the app was
    /// backgrounded or disconnected.
    let pendingClarify: ClarifyActivity?
    /// Further unanswered clarify server requests from `open_requests`
    /// (after the oldest, which rides `pendingClarify`).
    let additionalPendingClarifies: [ClarifyActivity]
    /// Every clarify question the session authority says is still open, by
    /// request id: its resume's `prompts`, with the open ones above. Nil
    /// when the resume carried no `prompts` (no session authority, or a
    /// `session.info`), which can leave an open question out.
    let openClarifyRequestIDs: Set<String>?
    /// Raw authoritative approval still blocking the session. AppState adds
    /// the enclosing runtime session id when normalizing the card.
    let pendingApprovalPayload: [String: AnyCodable]?
    /// Every approval the session authority still waits on in the chat:
    /// its resume's `prompts` of kind `approval`, each in its live
    /// `approval.request` payload's shape. Hermes' authority resume carries
    /// no `pending_approval`, so an approval asked while Conduit was away
    /// (its socket gone with the app in the background) comes back from
    /// here, with the resume itself, as Hermes' own clients show it again.
    let promptApprovalPayloads: [[String: AnyCodable]]
    /// Unanswered sudo / secret / vault requests re-announced by
    /// `session.resume` (`open_requests`), oldest first. Upstream never puts
    /// `open_requests` in `session.info`, so a live snapshot parses none.
    let pendingInputPrompts: [InputPromptActivity]
    /// The open connect card `session.resume` restores
    /// (`pending_connection`), as its `connection.request` payload.
    /// AppState adds the resumed session's id.
    let pendingConnectionPayload: [String: AnyCodable]?
    /// The agent's plan (Hermes 0.21+ `todo_state`), worked out by the
    /// gateway from the whole stored history; nil when the chat has none.
    let todoState: AgentPlan?
    /// The chat's queue on the session authority (`pending`): messages
    /// waiting their turn and turns a restart cut off. Nil when the snapshot
    /// lists none (the dashboard's, or a `session.info` about something else).
    let queuedPrompts: [QueuedPrompt]?
    /// A Stop holds the queue (`queue_held`): nothing in it starts until
    /// the person resumes it or sends again.
    let queueHeld: Bool?
    /// The prompt cache's deadline from the snapshot's `usage`
    /// (`info.usage.cache_warm_until`, PromptCache.swift).
    let promptCache: PromptCacheReading

    /// `session.resume` may include an in-flight or queued projection that is
    /// newer than the persisted database transcript. Keep that projection for
    /// a live turn; the REST transcript is otherwise the richer history view.
    var hasLiveProjection: Bool {
        [inflight, queued].contains { value in
            guard let value else { return false }
            // Mirror JavaScript's `Boolean(resumed.inflight || resumed.queued)`
            // check in Desktop. In particular, `queued: false` must not hide
            // the durable timestamped transcript.
            switch value {
            case .null:
                return false
            case .bool(let flag):
                return flag
            case .number(let number):
                return number != 0 && !number.isNaN
            case .string(let text):
                return !text.isEmpty
            case .array, .object:
                return true
            }
        }
    }

    /// Hermes is about to start the queue's head: nothing runs, nothing
    /// holds the queue, and it lists messages waiting with none started or
    /// cut off (`QueuedPrompt.startingRows`). Its `running: false` is the
    /// moment between a send's admission and its turn's start, not a turn
    /// that ended.
    var startsQueuedPrompts: Bool {
        guard running == false, queueHeld != true, let queuedPrompts else { return false }
        return !QueuedPrompt.startingRows(in: queuedPrompts).isEmpty
    }

    /// The in-flight projection holds text that has not reached state.db yet.
    /// A resumed live turn needs this prefix before it accepts new token deltas.
    var inflightAssistantText: String {
        guard let object = inflight?.objectValue else { return "" }
        return ["assistant", "text", "content"]
            .compactMap { object[$0]?.stringValue }
            .first { !$0.isEmpty } ?? ""
    }

    init(
        object: [String: AnyCodable],
        inflight: AnyCodable? = nil,
        queued: AnyCodable? = nil
    ) {
        running = object["running"]?.boolValue
        status = object["status"]?.stringValue
        model = object["model"]?.stringValue
        provider = object["provider"]?.stringValue
        cwd = object["cwd"]?.stringValue
        contextPercent = object["context_percent"]?.doubleValue
        contextUsed = object["context_used"]?.intValue
        contextMax = object["context_max"]?.intValue
        activeAgents = object["active_agents"]?.intValue ?? object["active_subagents"]?.intValue
        reasoningEffort = object["reasoning_effort"]?.stringValue
            ?? object["reasoning"]?.stringValue
        fast = object["fast"]?.boolValue
            ?? object["fast_mode"]?.boolValue
        serviceTier = object["service_tier"]?.stringValue
        yolo = object["yolo"]?.boolValue
        approvalsMode = object["approvals_mode"]?.stringValue
            ?? object["approval_mode"]?.stringValue
            ?? object["approvals"]?.objectValue?["mode"]?.stringValue
        pendingClarify = object["pending_clarify"]?.objectValue
            .flatMap { MessageNormalizer.pendingClarifyActivity(from: $0) }
        additionalPendingClarifies = (object["open_clarifies"]?.arrayValue ?? []).compactMap {
            $0.objectValue.flatMap { MessageNormalizer.pendingClarifyActivity(from: $0) }
        }
        let openClarifies = [pendingClarify?.requestId].compactMap { $0 } + additionalPendingClarifies.map(\.requestId)
        openClarifyRequestIDs = object["prompts"]?.arrayValue.map { prompts in
            Set(openClarifies + prompts.compactMap { prompt -> String? in
                guard let payload = prompt.objectValue, payload["kind"]?.stringValue == "clarify" else { return nil }
                return MessageNormalizer.clarifyActivity(from: payload)?.requestId
            })
        }
        pendingApprovalPayload = object["pending_approval"]?.objectValue
        promptApprovalPayloads = (object["prompts"]?.arrayValue ?? []).compactMap { prompt in
            guard let payload = prompt.objectValue, payload["kind"]?.stringValue == "approval" else { return nil }
            return payload
        }
        pendingInputPrompts = InputPromptActivity.pending(inOpenRequests: object["open_requests"])
        pendingConnectionPayload = object["pending_connection"]?.objectValue
        todoState = (object["todo_state"]?.anyValue as? [String: Any]).flatMap { AgentPlan(snapshot: $0) }
        queuedPrompts = QueuedPrompt.list(from: object["pending"])
        queueHeld = object["queue_held"]?.boolValue
        promptCache = PromptCacheReading(frame: object["usage"].map { ["usage": $0] })
        self.inflight = inflight
        self.queued = queued
    }
}

struct SessionResumeResult {
    let sessionId: String
    /// The durable stored-session key the response names, parsed from
    /// `stored_session_id` / `session_key` when the gateway provides one.
    /// Deliberately separate from `sessionId`: a returned runtime id alone is
    /// never proof of durable conversation identity.
    var storedSessionId: String? = nil
    let messages: [ChatMessage]
    let snapshot: SessionRuntimeSnapshot
    /// A standalone dashboard's Hermes (no session authority): the server
    /// requests (`srq-…`) still open in the chat. It leaves `open_requests`
    /// out of a resume when none is, and has since it first sent these
    /// requests, so there no list means none. Nil on the session authority,
    /// whose `prompts` say it (`openClarifyRequestIDs`), and while unknown.
    var standaloneOpenRequestIDs: Set<String>? = nil

    /// The same answer over other rows (Hermes' stored ones, or those on
    /// screen), with everything else it said kept.
    func carrying(_ rows: [ChatMessage]) -> SessionResumeResult {
        SessionResumeResult(
            sessionId: sessionId,
            storedSessionId: storedSessionId,
            messages: rows,
            snapshot: snapshot,
            standaloneOpenRequestIDs: standaloneOpenRequestIDs
        )
    }
}

/// Typed result of `session.compress` — the dedicated manual-compression RPC
/// the TUI and Hermes Desktop use for `/compress`. Shapes verified against
/// upstream `tui_gateway`:
/// - in-process compression (`_compress_live`): `status` of `"compressed"` or
///   `"aborted"`, `removed`, a `summary` object, and `messages` — the
///   post-compress history in the same shape `session.resume` returns;
/// - compute-host compression (`_compress_via_compute_host`): the host's
///   result forwarded verbatim (same fields), or `status: "pending"` when the
///   gateway's bounded wait expired while the host is still compressing;
/// - a concurrent compression already holding the lock:
///   `lock_held: true` with a human-readable `message` and no `status`.
/// The user turns `/undo` and `/retry` can rewind to, oldest first, and the
/// session fences the rewind presents.
struct SessionRewindSnapshot: Equatable {
    struct Turn: Equatable {
        /// The durable `messages.id` a rewind names.
        let rowID: Int
        /// The turn's text; nil when it held more than text (a picture or
        /// a file), which `/retry` can't send again as typed.
        let text: String?
        /// When it was sent (Unix seconds), for `/undo`'s line about the
        /// files the undone turns changed (`rollback.list`'s `undo_since`).
        var timestamp: Double? = nil
    }

    let turns: [Turn]
    let revision: Int?
    let generation: Int?
    /// The id the resume answered with: on `hermes dashboard`, the open
    /// chat's runtime id (a new one when the old one was reaped), which
    /// its `/undo` names; on the gateway's listener, the stored id.
    var runtimeSessionID: String? = nil

    init(turns: [Turn], revision: Int?, generation: Int?, runtimeSessionID: String? = nil) {
        self.turns = turns
        self.revision = revision
        self.generation = generation
        self.runtimeSessionID = runtimeSessionID
    }

    init(resume object: [String: AnyCodable]) {
        turns = (object["messages"]?.arrayValue ?? []).compactMap { Self.userTurn($0.objectValue ?? [:]) }
        revision = HermesClient.exactIntValue(object["revision"])
        generation = HermesClient.exactIntValue(object["execution_generation"])
        let answered = object["session_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        runtimeSessionID = answered.isEmpty ? nil : answered
    }

    /// Hermes' `_user_turns`: a live user row with a durable id, typed by a
    /// person (a /steer counts), never a compaction carrier or a row a
    /// compression archived.
    private static func userTurn(_ row: [String: AnyCodable]) -> Turn? {
        guard row["role"]?.stringValue == "user",
              let rowID = HermesClient.exactIntValue(row["row_id"]),
              row["archived"]?.boolValue != true,
              row["_compressed_summary"]?.boolValue != true else { return nil }
        switch row["display_kind"] {
        case nil, .null?, .string("")?, .string("steer")?: break
        default: return nil
        }
        let words = text(of: row["content"])
        // A note whose type a compaction's projection dropped (a cron
        // report folded into the summary's row) was never typed by anyone,
        // and Hermes' own count of the turns leaves it out. By its
        // metadata alone: a report the user pasted as their own message
        // is a turn of theirs.
        guard !MessageNormalizer.isUntypedNote(metadata: row["display_metadata"], text: nil) else { return nil }
        return Turn(rowID: rowID, text: words, timestamp: epochSeconds(row["timestamp"]))
    }

    /// A row's time as the epoch seconds Hermes' `undo_since` takes: a
    /// number as stored, or a string holding one or an ISO 8601 date (an
    /// older `session.resume`'s rows).
    static func epochSeconds(_ value: AnyCodable?) -> Double? {
        switch value {
        case .number(let seconds)?:
            return seconds
        case .string(let text)?:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let seconds = Double(trimmed) { return seconds }
            let plain = ISO8601DateFormatter()
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return (plain.date(from: trimmed) ?? fractional.date(from: trimmed))?.timeIntervalSince1970
        default:
            return nil
        }
    }

    /// A text turn's words; nil when a part isn't text. A stored prompt
    /// that held a picture (Hermes' stand-in lines after its text) held
    /// more than text, and the context Hermes stored after the picture is
    /// never the user's words (MessageNormalizer.removingTurnContext).
    static func text(of content: AnyCodable?) -> String? {
        switch content {
        case .string(let text)?:
            let typed = MessageNormalizer.removingTurnContext(text, stored: true)
            // A clip went with it (any of Hermes' clip lines: a hint, a
            // video's frame group, a soundtrack or text-mode note): more
            // than text, as a picture is.
            guard !MessageNormalizer.holdsClipLines(typed) else { return nil }
            return MessageNormalizer.trailingInlineImageMarkers(typed).count > 0 ? nil : typed
        case .array(let parts)? where !parts.isEmpty:
            var words: [String] = []
            for part in parts {
                guard let object = part.objectValue,
                      object["type"]?.stringValue == "text",
                      let text = object["text"]?.stringValue else { return nil }
                words.append(text)
            }
            let joined = words.joined(separator: "\n")
            // Clip lines in a text part are more than text too, as in a string (#4698's review).
            return MessageNormalizer.holdsClipLines(joined) ? nil : joined
        default:
            return nil
        }
    }
}

/// Hermes' answer to a rewind: how many rows it took back, and the user
/// turn it rewound to.
/// Hermes' file checkpoint verbs (`/rollback`).
enum RollbackMethod: String {
    case list = "rollback.list"
    case diff = "rollback.diff"
    case restore = "rollback.restore"
}

/// `/rollback`'s words: `[list]`, `diff <n|hash>`, or `<n|hash> [file]
/// [--all]`, as Hermes Desktop reads them. Nil for a usage error.
struct RollbackRequest: Equatable {
    let method: RollbackMethod
    /// Every param but the session's.
    let hash: String?
    let filePath: String?
    let all: Bool

    init?(argument: String) {
        let words = argument.split(whereSeparator: \.isWhitespace).map(String.init)
        let all = words.contains("--all")
        let rest = words.filter { $0 != "--all" }
        let first = rest.first?.lowercased() ?? ""
        if first.isEmpty || first == "list" || first == "ls" {
            guard rest.count <= 1, !all else { return nil }
            self.init(method: .list, hash: nil, filePath: nil, all: false)
        } else if first == "diff" {
            guard rest.count == 2, !all else { return nil }
            self.init(method: .diff, hash: rest[1], filePath: nil, all: false)
        } else {
            let file = rest.dropFirst().joined(separator: " ")
            self.init(method: .restore, hash: rest[0], filePath: file.isEmpty ? nil : file, all: all)
        }
    }

    init(method: RollbackMethod, hash: String?, filePath: String?, all: Bool) {
        self.method = method
        self.hash = hash
        self.filePath = filePath
        self.all = all
    }

    var params: [String: Any] {
        var params: [String: Any] = [:]
        if let hash { params["hash"] = hash }
        if let filePath { params["file_path"] = filePath }
        if all { params["all"] = true }
        return params
    }
}

struct SessionRewindReceipt: Equatable {
    /// Rows taken back (the authority's `rewound_count`; on `hermes
    /// dashboard`, the messages its `/undo` notice counts). Only whether
    /// it is above zero is read.
    let rewoundCount: Int
    /// The rewound turn's text; nil when it held more than text.
    let text: String?
    /// Hermes' line on the files the undone turns changed, when its answer
    /// carried it (`hermes dashboard`'s `/undo`); nil asks `rollback.list`.
    var filesLine: String? = nil

    init(rewoundCount: Int, text: String?, filesLine: String? = nil) {
        self.rewoundCount = rewoundCount
        self.text = text
        self.filesLine = filesLine
    }

    /// `hermes dashboard`'s `/undo N` answer: `prefill` with the words of
    /// the turn it went back to, and a notice whose first line counts the
    /// rows ("↶ Undid 2 turns (4 message(s)). …") and whose next lines, when
    /// there are any, name the files those turns changed.
    /// Any other answer took nothing back that Conduit can tell: it reads
    /// as nothing rewound, so /retry never sends the turn again on a guess.
    init(undoPrefill result: AnyCodable) {
        let object = result.objectValue ?? [:]
        guard object["type"]?.stringValue == "prefill" else {
            rewoundCount = 0
            text = nil
            filesLine = nil
            return
        }
        let lines = (object["notice"]?.stringValue ?? "")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        let counted = lines.first.flatMap { line -> Int? in
            guard let match = line.range(of: #"\((\d+) message"#, options: .regularExpression) else { return nil }
            return Int(line[match].filter(\.isNumber))
        }
        rewoundCount = counted ?? 1
        let words = object["message"]?.stringValue ?? ""
        // A clip turn's prefill is Hermes' lines, not the person's words.
        text = words.isEmpty || MessageNormalizer.holdsClipLines(words) ? nil : words
        let rest = lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        filesLine = rest.isEmpty ? nil : rest
    }

    init(result: AnyCodable) {
        let object = result.objectValue ?? [:]
        // Only `nothing` means nothing was taken back; an applied rewind
        // without its count still took back the target.
        let nothing = object["status"]?.stringValue == "nothing"
        rewoundCount = nothing ? 0 : (HermesClient.exactIntValue(object["rewound_count"]) ?? 1)
        text = SessionRewindSnapshot.text(of: object["target_message"]?.objectValue?["content"])
    }
}

struct SessionCompressResult {
    enum Status: Equatable {
        case compressed
        case pending
        case aborted
    }

    let status: Status?
    let lockHeld: Bool
    let message: String?
    let removed: Int?
    let messages: [ChatMessage]
    /// Distinguishes "gateway returned no transcript" from "returned an empty
    /// one" — an absent `messages` payload must never clear the transcript.
    let hasMessagesPayload: Bool
    let summaryHeadline: String?
    let summaryTokenLine: String?
    let summaryNote: String?
    /// `summary.aborted`. The compute-host result can carry the abort flag
    /// inside `summary` alone, so abort detection checks both fields.
    let summaryAborted: Bool
    /// Compute-host results carry the host's rendered feedback under
    /// `host_ack.output`; rendered when the response has no summary lines
    /// (upstream Desktop falls back to it before the removed-count text).
    let hostOutput: String?

    var isPending: Bool { status == .pending }
    var isAborted: Bool { status == .aborted || summaryAborted }

    /// Non-trapping exact `Int` extraction. Delegates to `HermesClient.exactIntValue`.
    private static func exactIntValue(_ value: AnyCodable?) -> Int? {
        HermesClient.exactIntValue(value)
    }

    init(from result: AnyCodable) {
        let object = result.objectValue ?? [:]
        switch object["status"]?.stringValue?.lowercased() {
        case "pending": status = .pending
        case "aborted": status = .aborted
        case "compressed": status = .compressed
        default: status = nil
        }
        lockHeld = object["lock_held"]?.boolValue == true
        message = object["message"]?.stringValue
        removed = Self.exactIntValue(object["removed"])
        hasMessagesPayload = object["messages"]?.arrayValue != nil
        messages = MessageNormalizer.normalizeMessages(object["messages"]?.arrayValue ?? [])
        let summary = object["summary"]?.objectValue ?? [:]
        summaryHeadline = summary["headline"]?.stringValue
        summaryTokenLine = summary["token_line"]?.stringValue
        summaryNote = summary["note"]?.stringValue
        summaryAborted = summary["aborted"]?.boolValue == true
        hostOutput = object["host_ack"]?.objectValue?["output"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct SessionBranchMessage {
    let role: MessageRole
    let content: String
    /// Hermes' durable row id, when the transcript has it: the session
    /// authority branches through a row rather than from copied text.
    var rowId: Int? = nil
    /// The chat's newest message, which needs no row to branch through.
    var isNewest = false
}

/// The end of a delegate agent's live transcript, from `subagent.tail`.
/// `available` is false before the agent has written anything and after it
/// ends.
struct SubagentTail: Equatable {
    var available: Bool
    var text: String
    var truncated: Bool
    /// The stored transcript's rows as the sheet draws them, what the agent
    /// said and each tool call as a row of its own (issue 4544); empty for
    /// the live tail, which is text alone.
    var entries: [Entry] = []
    /// The agent's own stored session, whose messages hold what its tools
    /// returned; nil for the live tail.
    var childSessionID: String? = nil

    /// One row of an agent's stored transcript.
    enum Entry: Equatable, Identifiable {
        case said(id: String, text: String)
        /// A tool call: Hermes' name for it, its short preview of what the
        /// call was given (`context`, 80 characters, never what the tool
        /// returned) and its arguments, when it has them. `id` is the call's
        /// own (`tool_call_id`), or the row's. `result` is what the tool
        /// returned, read apart (`withResults`).
        case tool(id: String, name: String, preview: String?, arguments: String?, result: String? = nil)

        var id: String {
            switch self {
            case .said(let id, _), .tool(let id, _, _, _, _): return id
            }
        }
    }

    /// The rows whose results can be read and haven't been: a call Hermes
    /// kept the id of, on one row alone (a provider can repeat an id).
    var unansweredCalls: Set<String> {
        var seen = Set<String>(), repeated = Set<String>(), open = Set<String>()
        for case .tool(let id, _, _, _, let result) in entries where id.hasPrefix(Self.callPrefix) {
            if !seen.insert(id).inserted { repeated.insert(id) }
            if result == nil { open.insert(id) }
        }
        return open.subtracting(repeated)
    }

    private static let callPrefix = "call-"

    /// The rows with what each tool returned, by row id.
    func withResults(_ results: [String: String]) -> SubagentTail {
        let open = unansweredCalls
        var filled = self
        filled.entries = entries.map { entry in
            guard case .tool(let id, let name, let preview, let arguments, _) = entry,
                  open.contains(id), let result = results[id] else { return entry }
            return .tool(id: id, name: name, preview: preview, arguments: arguments, result: result)
        }
        return filled
    }

    /// What each tool returned, by the row's id, from the agent's stored
    /// messages (`/api/sessions/{id}/messages`, oldest first).
    static func results(fromMessageRows rows: [Any], for entries: [Entry]) -> [String: String] {
        var names: [String: String] = [:]
        for case .tool(let id, let name, _, _, _) in entries { names[id] = name }
        var results: [String: String] = [:]
        for case let row as [String: Any] in rows where row["role"] as? String == "tool" {
            guard let call = row["tool_call_id"] as? String, let name = names[callPrefix + call] else { continue }
            let parts = (row["content"] as? [Any])?.compactMap { ($0 as? [String: Any])?["text"] as? String }
            let stored = row["content"] as? String ?? parts?.joined() ?? ""
            results[callPrefix + call] = readable(result: stored, tool: name)
        }
        return results
    }

    /// The most of a tool's preview or result a row opens to.
    static let shownCharacters = 2_000

    /// The part of a bundled tool's JSON result a person reads, by tool;
    /// desktop's `RESULT_BODY` is the same list.
    private static let resultBody: [String: [String]] = {
        let command = ["output", "output_preview"]
        return ["terminal": command, "process_manage": command, "process": command, "execute_code": command,
                "read_file": ["content"], "patch": ["diff"], "vision_analyze": ["analysis"]]
    }()

    private static let processTools: Set<String> = ["process_manage", "process"]

    /// A stored result as a JSON object: one Hermes cut by length (a long
    /// `process_manage` one) up to where the cut fell.
    private static func resultObject(_ text: String) -> [String: Any]? {
        func object(_ text: String) -> [String: Any]? {
            text.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        }
        return object(text) ?? CutJSON.closed(text).flatMap(object)
    }

    /// A result's field as words, nil when it has none.
    private static func said(_ value: Any?) -> String? {
        guard let words = (value as? String)?.trimmingCharacters(in: .newlines),
              !words.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return words
    }

    private static func failingCode(_ object: [String: Any]) -> String? {
        guard let code = object["exit_code"] as? NSNumber, CFGetTypeID(code) != CFBooleanGetTypeID(), code.intValue != 0 else {
            return nil
        }
        return "exit_code: \(code.intValue)"
    }

    /// A `process_manage` list as a person reads it: each command with its
    /// state, then the end of what it printed.
    private static func processList(_ object: [String: Any]) -> String? {
        let processes = (object["processes"] as? [Any] ?? []).compactMap { entry -> String? in
            guard let process = entry as? [String: Any] else { return nil }
            let command = [said(process["command"]), said(process["status"]).map { "(\($0))" }]
                .compactMap { $0 }.joined(separator: " ")
            let lines = [command.isEmpty ? nil : command, failingCode(process), said(process["output_preview"])].compactMap { $0 }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
        return processes.isEmpty ? nil : processes.joined(separator: "\n\n")
    }

    /// A stored tool result as a row shows it: out of the wrapper Hermes
    /// puts around web content, a bundled tool's output with its error and
    /// a failing exit code, other JSON indented while that fits, and anything
    /// else as it came. Nil when there's nothing to show.
    static func readable(result stored: String, tool: String) -> String? {
        var text = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        // `agent/tool_dispatch_helpers.py` wraps it: a header, a notice
        // paragraph, the result, a closing line (gone when Hermes cut a
        // long result).
        let closing = "</untrusted_tool_result>"
        while text.hasPrefix("<untrusted_tool_result source=\""), let notice = text.range(of: "\n\n") {
            text = text[notice.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasSuffix(closing) {
                text = text.dropLast(closing.count).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // Another tool's error can come with data, so its result stays whole.
        let tool = tool.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let keys = resultBody[tool], let object = resultObject(text) {
            let body = keys.lazy.compactMap { said(object[$0]) }.first ?? (processTools.contains(tool) ? processList(object) : nil)
            let read = [failingCode(object), said(object["error"]), body].compactMap { $0 }.joined(separator: "\n")
            if !read.isEmpty { return String(read.prefix(shownCharacters)) }
        }
        if let pretty = ToolResultPresentation.prettyJSON(text), pretty.count <= shownCharacters { text = pretty }
        return text.isEmpty ? nil : String(text.prefix(shownCharacters))
    }

    /// The tool rows still open after a poll. An id that left the window
    /// lets go; so does an `index-` id (a row Hermes kept without one)
    /// once the rows up to it changed, since that index may now name a
    /// neighbour (#4739's review).
    static func keptOpen(_ opened: Set<String>, was old: [Entry], now new: [Entry]) -> Set<String> {
        var kept = Set<String>()
        for (position, entry) in new.enumerated() where opened.contains(entry.id) {
            if entry.id.hasPrefix("index-") {
                guard old.count > position, Array(old[...position]) == Array(new[...position]) else { continue }
            }
            kept.insert(entry.id)
        }
        return kept
    }

    /// The rows as entries, by the same rules as `text`.
    static func entries(fromTranscriptRows rows: [[String: AnyCodable]], startsAtGoal: Bool) -> [Entry] {
        var entries: [Entry] = []
        var skippedGoal = !startsAtGoal
        for (index, row) in rows.enumerated() {
            guard row["row_kind"]?.stringValue ?? "message" == "message" else { continue }
            let text = (row["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            // Hermes' durable row id (`row_id`, or a numeric `id`) keeps a row's id across polls.
            let rowID = MessageNormalizer.durableRowId(in: row).map { "row-\($0)" } ?? "index-\(index)"
            switch row["role"]?.stringValue {
            case "user":
                if !skippedGoal { skippedGoal = true; continue }
                if !text.isEmpty { entries.append(.said(id: rowID, text: text)) }
            case "assistant":
                if !text.isEmpty { entries.append(.said(id: rowID, text: text)) }
            case "tool":
                let name = (row["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let callID = (row["tool_call_id"]?.stringValue).flatMap { $0.isEmpty ? nil : "call-\($0)" }
                let preview = (row["context"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                entries.append(.tool(id: callID ?? rowID, name: name,
                                     preview: preview.isEmpty ? nil : String(preview.prefix(shownCharacters)),
                                     arguments: arguments(row["args"])))
            default:
                continue
            }
        }
        return entries
    }

    /// A tool row's arguments as JSON, only small enough to name what the
    /// call was about (ChatStepLabel's subject), never shown raw.
    private static func arguments(_ value: AnyCodable?) -> String? {
        guard let object = value?.anyValue as? [String: Any], !object.isEmpty,
              JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              data.count <= 4_096 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// A delegate agent's stored transcript rows (oldest first) as the
    /// live tail reads: what it said, and each tool it ran on a `›` line.
    /// When the rows start at the transcript's beginning (`startsAtGoal`),
    /// the first user row is the goal the card already shows; system and
    /// compaction rows are bookkeeping. Both are left out.
    static func text(fromTranscriptRows rows: [[String: AnyCodable]], startsAtGoal: Bool) -> String {
        var lines: [String] = []
        var skippedGoal = !startsAtGoal
        for row in rows {
            guard row["row_kind"]?.stringValue ?? "message" == "message" else { continue }
            let text = (row["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            switch row["role"]?.stringValue {
            case "user":
                if !skippedGoal { skippedGoal = true; continue }
                if !text.isEmpty { lines.append(text) }
            case "assistant":
                if !text.isEmpty { lines.append(text) }
            case "tool":
                let name = (row["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { lines.append("› \(name)") }
            default:
                continue
            }
        }
        return lines.joined(separator: "\n\n")
    }
}

/// Typed result of `prompt.submit`, derived from the gateway's actual
/// response `status` field (verified against upstream `tui_gateway`):
/// `streaming` for a new turn, `steered`/`redirected`/`queued` when the
/// gateway applied its busy-input policy to a mid-turn submission. The busy
/// outcomes are NOT failures — Hermes accepted the text — but they prove the
/// session was RUNNING when the prompt landed, so a caller that believed the
/// session idle must adopt the authoritative busy state.
enum PromptSubmissionOutcome: Equatable {
    /// `{"status": "streaming"}` — the gateway started a new turn.
    case accepted
    /// `{"status": "steered"}` — injected into the live turn.
    case steered
    /// `{"status": "redirected"}` — live-turn correction accepted.
    case redirected
    /// `{"status": "queued"}` — held for the next turn.
    case queued

    var isBusySubmission: Bool { self != .accepted }

    init(gatewayStatus: String?) {
        switch gatewayStatus?.lowercased() {
        case "steered": self = .steered
        case "redirected": self = .redirected
        case "queued": self = .queued
        // "streaming" and any unrecognized success shape: the RPC envelope
        // succeeded, so the submission was accepted. Older gateways may omit
        // the status field; never invent a failure from a missing field.
        default: self = .accepted
        }
    }
}

/// One row of `session.active_list` — the gateway's authoritative in-memory
/// runtime registry. Reading it does not resume, focus, or otherwise mutate a
/// session (upstream contract), which makes it the only safe liveness probe
/// for a healthy foreground transition.
struct LiveSessionStatus: Equatable {
    /// The registry's runtime id for this live session.
    let runtimeSessionId: String
    /// The durable stored session key the runtime was resumed/created from.
    let storedSessionId: String
    /// Upstream `_session_live_status`: "working" | "waiting" | "starting" | "idle".
    let status: String
    let lastActive: TimeInterval?
    /// How many rows the runtime's history holds. It moves when a turn ends,
    /// whichever device ran it.
    let messageCount: Int?
    /// The running turn's reply so far, else its prompt (or the last row's
    /// text when idle): whitespace-collapsed, at most 160 characters.
    let preview: String?
    /// The row came from Hermes' session authority (it names its `source`),
    /// whose registry lists only the profile it was asked for. The legacy
    /// dashboard's rows carry no source, and its registry lists every
    /// profile's live chats whichever profile is named.
    let isProfileScoped: Bool

    /// Authoritative committed-busy state. Upstream `_session_live_status`
    /// reports "working" while the turn thread runs and "waiting" while a
    /// decision is pending. "starting" is deliberately excluded: it means
    /// `agent_build_started` with the ready event unset, which
    /// `_schedule_agent_build` also arms for PLAIN session.create /
    /// cold-resume pre-warm with no prompt involved — and because the
    /// starting check precedes the running check it can transiently mask a
    /// committed running turn during the submit→agent-ready window. Hermes
    /// Desktop likewise treats only working/waiting as busy. A "starting"
    /// row is runtime-present, liveness-inconclusive; the typed
    /// `prompt.submit` outcome is the authority for busy-input semantics.
    var isRunning: Bool { status == "working" || status == "waiting" }

    init(
        runtimeSessionId: String,
        storedSessionId: String,
        status: String,
        lastActive: TimeInterval? = nil,
        messageCount: Int? = nil,
        preview: String? = nil,
        isProfileScoped: Bool = false
    ) {
        self.runtimeSessionId = runtimeSessionId
        self.storedSessionId = storedSessionId
        self.status = status
        self.lastActive = lastActive
        self.messageCount = messageCount
        self.preview = preview
        self.isProfileScoped = isProfileScoped
    }

    init?(from object: [String: AnyCodable]) {
        guard let runtimeId = object["id"]?.stringValue, !runtimeId.isEmpty else {
            return nil
        }
        self.init(
            runtimeSessionId: runtimeId,
            storedSessionId: object["session_key"]?.stringValue ?? "",
            status: object["status"]?.stringValue ?? "idle",
            lastActive: object["last_active"]?.doubleValue,
            messageCount: HermesClient.exactIntValue(object["message_count"]),
            preview: object["preview"]?.stringValue,
            isProfileScoped: object.keys.contains("source")
        )
    }
}

/// Result of the newer active-turn correction RPC. `queued` is still a
/// successful delivery: Hermes accepted the correction while the agent was
/// in its short turn-build window and will run it next.
enum SessionRedirectOutcome: Equatable {
    case redirected
    case queued
    case rejected

    init(gatewayStatus: String?) {
        switch gatewayStatus?.lowercased() {
        case "redirected": self = .redirected
        case "queued": self = .queued
        default: self = .rejected
        }
    }
}

// MARK: - Pending Request

private struct PendingRequest {
    let continuation: CheckedContinuation<AnyCodable, Error>
    let timer: Timer?
    /// What was asked, so a refusal can name it.
    var method: String = ""
    /// The session the request names, if any: a call's request goes on
    /// across a profile switch that keeps the call (`handOffSocket`).
    var sessionID: String? = nil
    /// A live call's request that names no session yet (its job's
    /// `session.create`): carried on with the call's others.
    var isCallRequest = false
    /// The client holding the request: its timeout, cancellation and send
    /// failure settle it there, wherever it was carried on to.
    let home: PendingRequestHome
}

/// Where a pending request lives now. Its timer and its task's cancellation
/// hold this, never the client that sent it, which a hand-off leaves behind.
@MainActor
final class PendingRequestHome {
    weak var client: HermesClient?
    init(_ client: HermesClient) { self.client = client }
}

/// Set around a live call's requests that name no session of the call's
/// yet (its job's `session.create`), so a profile switch the call goes on
/// across carries them on with the socket (`handOffSocket`).
enum CallRequestScope {
    @TaskLocal static var isCallRequest = false
}

// MARK: - WebSocket seam

/// The slice of `URLSessionWebSocketTask` that `HermesClient` depends on, so
/// the client can be driven against a fake transport in tests without a real
/// network. `AnyObject`-bound so the `===` identity checks (which tell a
/// superseded receive loop apart from the current socket) keep working on the
/// existential type.
protocol HermesWebSocket: AnyObject {
    var closeCode: URLSessionWebSocketTask.CloseCode { get }
    func resume()
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func receive() async throws -> URLSessionWebSocketTask.Message
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void)
}

extension URLSessionWebSocketTask: HermesWebSocket {}

/// Produces sockets for a `HermesClient` and owns the underlying session.
/// `makeSocket` wires the handshake callbacks (`onOpen` / `onCloseBeforeOpen`,
/// mirroring `URLSessionWebSocketDelegate`); `invalidate` tears the session
/// down. The production impl is a faithful extraction of the client's former
/// inline `URLSession` logic; tests supply a fake. All methods are invoked from
/// `HermesClient` on the MainActor; the protocol is left nonisolated so the
/// `URLSessionWebSocketTransport` default doesn't force closure-isolation hoops.
protocol HermesWebSocketTransport: AnyObject {
    func makeSocket(
        request: URLRequest,
        onOpen: @escaping (any HermesWebSocket) -> Void,
        onCloseBeforeOpen: @escaping (any HermesWebSocket) -> Void
    ) -> any HermesWebSocket

    func invalidate()

    /// The HTTP status that refused `socket`'s upgrade (a refused redirect's
    /// 3xx, or a final non-101 answer); nil when there was none.
    func handshakeStatus(for socket: any HermesWebSocket) -> Int?

    /// Where a refused redirect of `socket`'s upgrade pointed; nil when it
    /// wasn't redirected.
    func refusedRedirectTarget(for socket: any HermesWebSocket) -> URL?
}

extension HermesWebSocketTransport {
    func handshakeStatus(for socket: any HermesWebSocket) -> Int? { nil }
    func refusedRedirectTarget(for socket: any HermesWebSocket) -> URL? { nil }
}

/// Production transport: one `URLSession` per socket, delegate-driven
/// handshake. The session is ephemeral and cookie-less: the upgrade carries
/// only what the request builder put on it (the ticket, proxy headers and,
/// in native mode, the dashboard's bearer), and a redirect is never
/// followed.
final class URLSessionWebSocketTransport: HermesWebSocketTransport {
    /// Explicit incoming-message bound for the production socket. URLSession's
    /// own default (1 MiB) closes the connection with close code 1009 as soon
    /// as a single WebSocket message exceeds it, which is how resuming a large
    /// session — one huge `session.resume` frame — used to kill Conduit's
    /// connection in a reconnect loop (issue #106). The compact resume keeps
    /// transcript-sized payloads off the socket, but other frames can still
    /// be large (Hermes sends a tool's whole result in `tool.complete`): a
    /// bot that sent videos made 4 MiB too small, and the socket closed with
    /// 1009 after each of its replies. 64 MiB takes those while staying
    /// bounded.
    static let maximumMessageSize = 64 * 1024 * 1024

    private var session: URLSession?
    private var delegate: DashboardWebSocketDelegate?
    /// The refused upgrade's status, handed over as the socket ends before
    /// opening: the delegate forgets its own record at that moment, and
    /// `handshakeStatus(for:)` is read later, on the main actor.
    private let refusalLock = NSLock()
    private var refusedStatus: Int?
    private var refusedTarget: URL?

    /// URLSession only confirms the WebSocket handshake through its delegate.
    /// The client must not issue session RPCs or paint a green indicator
    /// before `onOpen`, otherwise a just-opened socket can race its first
    /// `session.resume`. A refused upgrade ends in `onCloseBeforeOpen` at
    /// once, with its status readable through `handshakeStatus(for:)`.
    func makeSocket(
        request: URLRequest,
        onOpen: @escaping (any HermesWebSocket) -> Void,
        onCloseBeforeOpen: @escaping (any HermesWebSocket) -> Void
    ) -> any HermesWebSocket {
        session?.invalidateAndCancel()
        session = nil
        delegate = nil
        let delegate = DashboardWebSocketDelegate()
        let session = URLSession(
            configuration: DashboardWebSocketSessionPolicy.configuration(waitsForConnectivity: true),
            delegate: delegate,
            delegateQueue: nil
        )
        self.session = session
        self.delegate = delegate
        refusalLock.lock()
        refusedStatus = nil
        refusedTarget = nil
        refusalLock.unlock()
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = Self.maximumMessageSize
        delegate.register(task, handlers: .init(
            onOpen: { [weak task] in if let task { onOpen(task) } },
            onEndBeforeOpen: { [weak self, weak task] status, target in
                if let self, let status {
                    self.refusalLock.lock()
                    self.refusedStatus = status
                    self.refusedTarget = target
                    self.refusalLock.unlock()
                }
                if let task { onCloseBeforeOpen(task) }
            }
        ))
        return task
    }

    func invalidate() {
        session?.invalidateAndCancel()
        session = nil
        delegate = nil
    }

    deinit {
        session?.invalidateAndCancel()
    }

    func handshakeStatus(for socket: any HermesWebSocket) -> Int? {
        guard let task = socket as? URLSessionWebSocketTask else { return nil }
        if let status = delegate?.handshakeStatus(of: task) { return status }
        // The last socket made here: a recorded refusal is this socket's.
        refusalLock.lock()
        defer { refusalLock.unlock() }
        return refusedStatus
    }

    func refusedRedirectTarget(for socket: any HermesWebSocket) -> URL? {
        guard socket is URLSessionWebSocketTask else { return nil }
        refusalLock.lock()
        defer { refusalLock.unlock() }
        return refusedTarget
    }
}

// MARK: - HermesClient

/// Holds `HermesClient.SendWatch` for the answer being sent.
enum AuthorityAnswerSend {
    @TaskLocal static var watch: HermesClient.SendWatch?
}

@MainActor
final class HermesClient: ObservableObject {

    private let logger = Logger(subsystem: "com.milim.relay", category: "HermesClient")

    // Published state for SwiftUI views
    @Published private(set) var isConnected = false

    // Non-published internal state
    private var socket: (any HermesWebSocket)?
    private var transport: (any HermesWebSocketTransport)?
    private let transportFactory: @MainActor () -> any HermesWebSocketTransport
    private var requestId = 0
    private var pending = [Int: PendingRequest]()
    /// Server→client request ids this client has presented and not yet
    /// answered (or seen withdrawn). Not cleared by `connect()`, but AppState
    /// builds a fresh client per reconnect, so in practice this is rebuilt
    /// from `session.resume`'s `open_requests` (same ids) on each connection.
    private var openServerRequestIDs = Set<String>()
    /// Bot Screen sudo asks still open, by request id, with the profile key
    /// they're for: a screen view opened after one came finds it here.
    private(set) var pendingDisplaySudo: [String: String] = [:]
    /// Approval server request id (`srq-…`) → the approval queue
    /// `request_id` its card is keyed by (and the session the request named),
    /// so `request.cancel` can reach it. Rebuilt like `openServerRequestIDs`.
    private var approvalQueueIDs = [String: (queueID: String, sessionId: String)]()
    /// Clarify / input-prompt server request id → the session the request
    /// named, the fallback for a `request.cancel` whose envelope omits
    /// `session_id`.
    private var clarifySessions = [String: String]()
    /// The socket `client.capabilities` was sent on, so a repeated
    /// `gateway.ready` does not advertise twice on one connection.
    private weak var advertisedSocket: AnyObject?
    /// `client.capabilities` → `declines_not_shown`: the gateway counts a
    /// 4404 "not shown here" as one client declining a window-owned request
    /// rather than as its answer.
    private var backendCountsDeclines = false
    /// True between sending `client.capabilities` and its reply, while
    /// `backendCountsDeclines` is not yet known.
    private var capabilityReplyPending = false
    /// Window-owned request ids that arrived while `capabilityReplyPending`:
    /// declined (or not) once the reply says whether declines are counted.
    private var deferredWindowOwnedDeclines: [String] = []
    /// This socket's session verbs are answered by Hermes' session
    /// authority: the gateway's own listener, which serves the Webapp
    /// (`hermes webapp`) and the native clients, says so in its
    /// `gateway.ready` (`session_authority: true`). `hermes dashboard`
    /// answers them with its TUI gateway instead. The two take different
    /// shapes for the same verbs, so each request is built for the one
    /// this socket reached (#1618).
    private(set) var speaksSessionAuthority = false
    /// Whether this socket's `gateway.ready` has been read. A create that
    /// must carry its `request_id` waits for it before choosing the server's
    /// shape (#5019); the gateway writes it first on every new socket.
    private var hasReadGatewayReady = false
    /// Creates waiting for this socket's `gateway.ready`, by waiter id, with
    /// the deadline that ends a wait on a host that sends none.
    private struct GatewayReadyWaiter {
        let continuation: CheckedContinuation<Result<Void, Error>, Never>
        let deadline: Task<Void, Never>
    }
    private var gatewayReadyWaiters: [UUID: GatewayReadyWaiter] = [:]
    /// The gateway writes its ready first on every socket, so one that hasn't
    /// come by now isn't coming: shorter than an answer's `requestTimeout`.
    var gatewayReadyTimeout: Duration = .seconds(10)
    /// The gateway pushes `sessions.changed` when a stored chat moves, from
    /// any process, and says so in its `gateway.ready` (`change_events:
    /// true`, every Hermes since July 2026). The Chats list then reads the
    /// catalog on that signal and keeps its own timed reads as a slow
    /// backstop (issue 851); without it, the timed reads are all it has.
    /// Set from `gateway.ready`; tests set it.
    var sendsChangeEvents = false
    /// The authority's fences per session id, from snapshots, events and
    /// refusals: `execution_generation` names the running turn a steer,
    /// interrupt or answer is for; `revision` is what a `session.mutate`
    /// expects.
    private var executionGenerations: [String: Int] = [:]
    private var sessionRevisions: [String: Int] = [:]
    /// The profile a chat in another profile (a Bot Chat) was opened or
    /// made under, by session id. A gateway that serves several profiles
    /// on one socket finds a session only under the profile its request
    /// names, so every later request about that chat (the send, the
    /// reasoning, Fast and YOLO switches, a model pick, a stop) names it
    /// too, not just the resume: unnamed, it went to the client's own
    /// profile and came back `not_found`. A socket handoff and a fresh
    /// client on the same dashboard (`inheritSessionProfiles`) keep it.
    private var sessionProfiles: [String: String] = [:]
    /// Where the voice messages this client sent up are on Hermes' machine,
    /// by the reference their prompt names them with (VoiceMessageArrival).
    var voiceMessageFiles: [String: String] = [:]
    /// The chats this socket has resumed (`session.resume` answered on
    /// it). A resume of one of them is a read on a chat the socket
    /// already holds, so it never sends the reconnect's replay first.
    /// A socket handed on keeps them.
    private var resumedOnThisSocket = Set<String>()
    /// An open approval or clarify prompt's id → its session and the turn
    /// that asked, which the authority's answers name.
    private var authorityPrompts: [String: (sessionId: String, generation: Int)] = [:]
    /// A prompt's session, so an answer to a card whose prompt this socket
    /// can't name knows which chat to read it from. `connect()` clears it
    /// with the fences; a socket handoff carries it over (`adoptSocket`).
    private var authorityPromptSessions: [String: String] = [:]
    /// A card's answer that never went out: reading the chat for a prompt
    /// this socket didn't see asked failed first (a timeout, a dropped
    /// socket). Nothing refused it, so it reads as unreachable, not as
    /// refused, and can be sent again.
    struct AnswerNotSent: Error, LocalizedError {
        let underlying: Error
        var errorDescription: String? { UserFacingError.message(for: underlying) }
    }

    /// The chat's resume read before an unseen prompt's answer. A missing
    /// chat's error is rethrown as it is, for the caller to read as no
    /// longer active; any other failure means the answer was never sent.
    private func readPromptsBeforeAnswer(_ sessionId: String, profile: String?) async throws {
        do {
            _ = try await resumeSessionObject(sessionId, omitMessages: true, profile: profile)
        } catch let error where !(error is CancellationError) && !Self.isSessionNotFoundError(error) {
            throw AnswerNotSent(underlying: error)
        }
    }

    /// Prompts this client sent an answer for that came back with neither a
    /// status nor a refusal (the socket dropped, a timeout). A retry that
    /// then hears `already_resolved` may be our own answer or a timeout's,
    /// so it reads as no longer active rather than another surface's. Shared by
    /// every client, since a reconnect builds a new one and a drop is the
    /// usual reason to retry; prompt ids are unique, so one server's never
    /// reads as another's. Main-actor isolated with the class, like every
    /// other member here. An entry ends with its retry's answer or refusal;
    /// past 256 never retried, the oldest goes first (a retry that old reads
    /// as it would without one).
    @MainActor private static var unconfirmedAuthorityAnswers = UnconfirmedAnswers()
    private var unconfirmedAuthorityAnswers: UnconfirmedAnswers {
        get { Self.unconfirmedAuthorityAnswers }
        set { Self.unconfirmedAuthorityAnswers = newValue }
    }

    /// The ids in `unconfirmedAuthorityAnswers`, oldest first.
    struct UnconfirmedAnswers {
        static let limit = 256
        private(set) var ids: [String] = []

        mutating func insert(_ id: String) {
            ids.removeAll { $0 == id }
            ids.append(id)
            if ids.count > Self.limit { ids.removeFirst(ids.count - Self.limit) }
        }

        @discardableResult
        mutating func remove(_ id: String) -> String? {
            guard let index = ids.firstIndex(of: id) else { return nil }
            return ids.remove(at: index)
        }
    }

    /// Set around an answer's `rpc` so a send the socket refused (the frame
    /// never went out) isn't recorded as an answer that may have been taken.
    @MainActor final class SendWatch {
        var unwritten = false
    }
    private var closedIntentionally = false
    // nonisolated(unsafe): deinit cancels them; cancel() is thread-safe.
    nonisolated(unsafe) private var receiveTask: Task<Void, Never>?
    private var socketHasOpened = false
    private var openContinuation: CheckedContinuation<Void, Error>?
    nonisolated(unsafe) private var openTimeoutTask: Task<Void, Never>?
    /// Keepalive: a `ping` after `keepaliveInterval` without any frame from
    /// the gateway. Tailscale relays, carrier NATs and proxies drop idle
    /// connections without a close, so a quiet socket can be dead for
    /// minutes before the next send finds out. The ping keeps the path warm
    /// and finds a dead one while nobody is waiting on it.
    // nonisolated(unsafe): deinit cancels it; cancel() is thread-safe.
    nonisolated(unsafe) private var keepaliveTask: Task<Void, Never>?
    private var lastInboundAt = Date()
    /// Requests with a large frame (a picture going up) the socket is still
    /// writing, until the write finishes or the request's own budget ends.
    /// One can take a minute on a slow link, and a ping queued behind it
    /// can't be answered before it's through (#1265).
    private var requestsBeingWritten: Set<Int> = []
    /// A frame this size or larger counts as being written until the socket
    /// says it's through; a smaller one goes out at once.
    static let largeFrameBytes = 256 * 1024
    private var isProbing = false
    /// Set just before this client closes its own socket for a lost ping,
    /// so the drop it causes is reported as the keepalive's, not as the
    /// close the cancel itself leaves behind.
    private var ownCloseCause: String?
    /// Why the socket last dropped under this client, for the connection
    /// timeline (Diagnostics & logs > Last connection): who ended it and how
    /// long the gateway had been quiet. Host-free, like the timeline.
    private(set) var lastDropDescription: String?
    /// When this client's socket opened; a socket handed on at a profile
    /// switch keeps its predecessor's time. Survives the drop, so the drop
    /// can say how long the socket was open.
    private(set) var socketOpenedAt: Date?
    private let keepaliveInterval: TimeInterval?
    private let backgroundKeepaliveInterval: TimeInterval?
    /// Off screen (audio keeps Conduit running): the longer quiet interval.
    private var keepaliveBackgrounded = false
    private let keepalivePingTimeout: TimeInterval
    private let monitorsPath: Bool
    /// Bumped by every connect(): a connect suspended while its upgrade is
    /// authorized must not install a socket after a newer one began.
    private var connectGeneration: UInt64 = 0

    let connection: HermesConnection
    let profile: String?
    let cloudflareAccess: CloudflareAccessCredentials?
    /// The selected dashboard's upgrade authorization: in cookie mode the
    /// dashboard's own session cookies for this address. Nil keeps the
    /// upgrade to the connection's ticket and proxy headers (tests, legacy
    /// callers).
    let requestAuthorizer: (any DashboardUpgradeAuthorizing)?

    // Callback for stream events (set by AppState)
    var onEvent: ((StreamEvent) -> Void)?
    /// Each request's method, when it was sent and how it ended, once its
    /// answer, timeout or cancellation is in. Observational: Last connection
    /// lists the slow ones (AppState.noteRequestInTimeline).
    var onRequestAnswered: ((_ method: String, _ sentAt: Date, _ error: Error?) -> Void)?
    /// Holds a reply's text while it could still be a silence marker, so
    /// `[SILENT]` never reaches `onEvent` (issue 2700).
    private var silenceMarkerFilter = SilenceMarkerStreamFilter()
    var onDisconnected: (() -> Void)?

    static let requestTimeout: TimeInterval = 30
    /// A model list refresh fetches every provider's live list first.
    static let modelRefreshTimeout: TimeInterval = 60
    /// An upload's budget: two minutes, or about 1 s for every 64 KB of
    /// request (about 0.5 Mbit/s) if that is longer, the rate a group room's
    /// upload allows, so a large file on a slow link isn't cut off (#1265).
    static let minimumUploadTimeout: TimeInterval = 120
    static func uploadTimeout(forPayloadCharacters count: Int) -> TimeInterval {
        max(minimumUploadTimeout, TimeInterval(count) / 64_000)
    }
    static let promptSubmitTimeout: TimeInterval = 180 // 3 minutes
    static let titleGenerationTimeout: TimeInterval = 90
    /// `reload.mcp` connects each configured MCP server before it answers.
    static let mcpReloadTimeout: TimeInterval = 120
    /// The legacy full-transcript resume is the RPC most likely to carry the
    /// largest payload over the slowest connections (issue #106 follow-up),
    /// so it gets a bounded-but-generous budget instead of the ordinary
    /// request timeout.
    static let legacyResumeTimeout: TimeInterval = 60
    /// Budget for the `session.active_list` liveness probe. It sits on
    /// latency-sensitive paths — the foreground refresh and the pre-send
    /// stale-idle correction — so a stalled gateway must fail it fast instead
    /// of holding the composer for the generic request timeout. 8s matches
    /// the old `session.list` health-check budget; a timed-out probe takes
    /// the same fallback paths as any other probe failure.
    static let livenessProbeTimeout: TimeInterval = 8
    /// Budget for the foreground `ping` (`healthCheck`). See there.
    static let pingTimeout: TimeInterval = 5
    /// Quiet time before a keepalive `ping` (PollCadence explains the 30 s
    /// against Hermes' own 20 s socket ping and a proxy's 60 s idle limit).
    static let defaultKeepaliveInterval: TimeInterval = PollCadence.keepaliveForeground
    /// The same while Conduit is off screen and audio keeps it running.
    static let defaultBackgroundKeepaliveInterval: TimeInterval = PollCadence.keepaliveBackground
    /// A keepalive ping waits longer than the foreground one: nobody is
    /// waiting on it, and a relayed path can be slow without being dead.
    static let keepalivePingTimeout: TimeInterval = 10
    /// Dedicated budget for `session.compress`. Manual compression is
    /// LLM-bound and routinely outlives the generic request timeout on large
    /// sessions, while the gateway keeps compressing after the client gives
    /// up. Its compute-host wait alone runs for up to
    /// `compression.context_total_ceiling_seconds + 30s`, capped at 630s
    /// (upstream `tui_gateway/compute_host_bridge.py`
    /// `_COMPUTE_HOST_COMPRESS_WAIT_CAP_SECS`), and then answers
    /// `status: "pending"` rather than an error — so this budget must sit
    /// above that cap or the client reports a false timeout while the host is
    /// still compressing (upstream #97948; Hermes Desktop parity:
    /// `SESSION_COMPRESS_TIMEOUT_MS = 660_000`).
    static let sessionCompressTimeout: TimeInterval = 660
    /// Approval queue hydration is optional recovery context. It must never
    /// hold foreground restoration behind the ordinary RPC timeout.
    static let pendingApprovalsTimeout: TimeInterval = 3

    /// Non-trapping exact `Int` extraction. `Int(Double)` traps outside the
    /// Int64 range, and numeric fields can be gateway-authored — a hostile or buggy
    /// payload must degrade to invalid response or unknown, never crash the client.
    /// Non-integer doubles, NaN, infinity, and out-of-range numbers are rejected:
    /// only exact whole values convert.
    nonisolated static func exactIntValue(_ value: AnyCodable?) -> Int? {
        guard case .number(let n)? = value else { return nil }
        guard n.isFinite,
              n >= -9_223_372_036_854_775_808.0, // Int.min == -2^63, exact as Double
              n < 9_223_372_036_854_775_808.0,   // 2^63 itself already overflows
              n == n.rounded(.towardZero) else {
            return nil
        }
        return Int(n)
    }

    init(
        connection: HermesConnection,
        profile: String? = nil,
        cloudflareAccess: CloudflareAccessCredentials? = nil,
        requestAuthorizer: (any DashboardUpgradeAuthorizing)? = nil,
        transportFactory: @escaping @MainActor () -> any HermesWebSocketTransport = { URLSessionWebSocketTransport() },
        keepaliveInterval: TimeInterval? = HermesClient.defaultKeepaliveInterval,
        backgroundKeepaliveInterval: TimeInterval? = HermesClient.defaultBackgroundKeepaliveInterval,
        keepalivePingTimeout: TimeInterval = HermesClient.keepalivePingTimeout,
        monitorsPath: Bool = true
    ) {
        self.monitorsPath = monitorsPath
        self.keepaliveInterval = keepaliveInterval
        // Never shorter than the foreground interval (tests pass short ones).
        self.backgroundKeepaliveInterval = keepaliveInterval.map { max($0, backgroundKeepaliveInterval ?? $0) }
        self.keepalivePingTimeout = keepalivePingTimeout
        self.connection = connection
        self.profile = profile
        self.cloudflareAccess = cloudflareAccess
        self.requestAuthorizer = requestAuthorizer
        self.transportFactory = transportFactory
    }

    deinit {
        keepaliveTask?.cancel()
        receiveTask?.cancel()
        openTimeoutTask?.cancel()
    }

    // MARK: - Connection

    func connect() async throws {
        // Tear down any prior connection in full before installing a new one —
        // this mirrors disconnect()'s cleanup. Cancelling the receive task alone
        // is not enough: URLSessionWebSocketTask.receive() does not honor
        // cooperative cancellation, so a superseded loop stays alive until its
        // socket actually errors; cancelling the socket + invalidating the
        // session forces that error, after which the loop's identity guard
        // no-ops its late catch. Resuming the open continuation and failing
        // pending RPCs here also covers the case where the new connect() throws
        // before its own waitForSocketOpen (e.g. invalid URL) — without it the
        // prior connect() would hang forever and its RPCs would wait out their
        // own timers. (AppState makes a fresh HermesClient per reconnect and
        // disconnects the old one first, so this is defense-in-depth against an
        // intra-instance reconnect — which no caller does today.)
        receiveTask?.cancel()
        receiveTask = nil
        stopKeepalive()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        transport?.invalidate()
        transport = nil
        openTimeoutTask?.cancel()
        openTimeoutTask = nil
        openContinuation?.resume(throwing: HermesError.connectionClosed)
        openContinuation = nil
        isConnected = false
        failAllPendingRequests(with: HermesError.connectionClosed)
        // Per-connection capability state. The open-request bookkeeping is
        // not cleared here; AppState builds a fresh client per reconnect, so
        // it is rebuilt from `session.resume` on that client.
        advertisedSocket = nil
        backendCountsDeclines = false
        capabilityReplyPending = false
        deferredWindowOwnedDeclines = []
        speaksSessionAuthority = false
        sendsChangeEvents = false
        hasReadGatewayReady = false
        executionGenerations = [:]
        sessionRevisions = [:]
        authorityPrompts = [:]
        authorityPromptSessions = [:]
        // A token binds the session's revision on the old socket's server.
        modelConfirmTokens = [:]
        authorityRunningSessions = []
        authorityLostTurnSessions = []
        authorityAliases = [:]
        resumedOnThisSocket = []

        closedIntentionally = false
        socketHasOpened = false
        connectGeneration &+= 1
        let generation = connectGeneration

        let request = try await upgradeRequest(ticket: connection.ticket, generation: generation)
        let socket = try await openSocket(with: request, generation: generation)
        isConnected = true
        hasDropped = false
        lastDropDescription = nil
        ownCloseCause = nil
        socketOpenedAt = Date()
        logger.notice("WebSocket handshake completed")

        // Start listening for messages
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(on: socket)
        }
        startKeepalive(for: socket)
    }

    /// Hands this client's open socket to `successor`, a client for another
    /// profile on the same dashboard, instead of closing it. The socket
    /// isn't tied to a profile (every request names its own), so a profile
    /// switch skips a new ticket and socket, two seconds and more on a slow
    /// path (#1442). This client ends as if disconnected: its requests still
    /// waiting fail, and frames still coming reach only `successor`, whose
    /// request ids carry on from this client's so a late answer to one of
    /// this client's requests matches nothing there. False, with nothing
    /// changed, when there's no open socket to hand on.
    @discardableResult
    ///
    /// Requests naming one of `carryingSessions` (a live call's, on a switch
    /// the call goes on across) aren't failed: the successor takes them, so
    /// their replies on the same socket still answer them. A spoken job's
    /// submit in flight then still learns it started rather than failing
    /// and cancelling the turn.
    func handOffSocket(
        to successor: HermesClient,
        carryingSessions: Set<String> = [],
        carryingCallRequests: Bool = false
    ) -> Bool {
        guard canHandOffSocket, let socket,
              successor !== self, successor.socket == nil,
              successor.connection.baseUrl == connection.baseUrl else { return false }
        closedIntentionally = true
        stopKeepalive()
        let carried = pending.filter { _, request in
            (carryingCallRequests && request.isCallRequest)
                || request.sessionID.map { carryingSessions.contains($0) } == true
        }
        for id in carried.keys { pending.removeValue(forKey: id) }
        failAllPendingRequests(with: HermesError.connectionClosed)
        for request in carried.values { request.home.client = successor }
        successor.pending.merge(carried) { mine, _ in mine }
        self.socket = nil
        isConnected = false
        socketSuccessor = successor
        handedSocketTo = successor
        successor.adoptSocket(socket, transport: transport, from: self)
        transport = nil
        // Not cancelled: the receive it runs brings the socket's next frame
        // to the successor, and a later disconnect() must not end it as a drop.
        receiveTask = nil
        return true
    }

    /// Whether `handOffSocket` would hand the socket on: it's open, no large
    /// frame is still being written (the successor's pings would wait
    /// behind it and close the socket, #1265), and the gateway has answered
    /// this socket's `client.capabilities` (its reply would come to a
    /// client that never asked, and the successor wouldn't advertise again).
    /// A socket whose close frame has come in, before its receive fails,
    /// isn't open.
    var canHandOffSocket: Bool {
        socket?.closeCode == .invalid && isConnected && socketHasOpened && !closedIntentionally
            && requestsBeingWritten.isEmpty && !capabilityReplyPending
    }

    private func adoptSocket(
        _ socket: any HermesWebSocket,
        transport: (any HermesWebSocketTransport)?,
        from predecessor: HermesClient
    ) {
        self.socket = socket
        self.transport = transport
        // The socket is this client's again: nothing to follow on.
        handedSocketTo = nil
        requestId = max(requestId, predecessor.requestId)
        connectGeneration &+= 1
        socketHasOpened = true
        closedIntentionally = false
        // The gateway already has this socket's capabilities.
        advertisedSocket = predecessor.advertisedSocket
        backendCountsDeclines = predecessor.backendCountsDeclines
        // The same socket, so the same server and the same fences.
        speaksSessionAuthority = predecessor.speaksSessionAuthority
        sendsChangeEvents = predecessor.sendsChangeEvents
        hasReadGatewayReady = predecessor.hasReadGatewayReady
        // What this gateway refused, it refuses on this socket too, so no send pays the refused round trip
        // again after a profile switch (issue 3538).
        gatewayRefusesQueueVerbProfile = predecessor.gatewayRefusesQueueVerbProfile
        gatewayRefusesVoiceTurn = predecessor.gatewayRefusesVoiceTurn
        gatewayRefusesTitlePreview = predecessor.gatewayRefusesTitlePreview
        gatewayRefusesNoAttachments = predecessor.gatewayRefusesNoAttachments
        gatewayRefusesQueued = predecessor.gatewayRefusesQueued
        gatewayRefusesHiddenPrompts = predecessor.gatewayRefusesHiddenPrompts
        gatewayRefusesCwdExplicit = predecessor.gatewayRefusesCwdExplicit
        executionGenerations.merge(predecessor.executionGenerations) { mine, _ in mine }
        sessionRevisions.merge(predecessor.sessionRevisions) { mine, _ in mine }
        sessionProfiles.merge(predecessor.sessionProfiles) { mine, _ in mine }
        resumedOnThisSocket.formUnion(predecessor.resumedOnThisSocket)
        authorityPrompts.merge(predecessor.authorityPrompts) { mine, _ in mine }
        authorityPromptSessions.merge(predecessor.authorityPromptSessions) { mine, _ in mine }
        // A confirm token belongs to the socket, which stays the same.
        modelConfirmTokens.merge(predecessor.modelConfirmTokens) { mine, _ in mine }
        authorityRunningSessions.formUnion(predecessor.authorityRunningSessions)
        authorityLostTurnSessions.formUnion(predecessor.authorityLostTurnSessions)
        for group in Set(predecessor.authorityAliases.values) { noteAuthorityAliases(group) }
        // Server requests still open on the socket come here, so a later
        // request.cancel still withdraws their cards.
        openServerRequestIDs.formUnion(predecessor.openServerRequestIDs)
        pendingDisplaySudo.merge(predecessor.pendingDisplaySudo) { mine, _ in mine }
        approvalQueueIDs.merge(predecessor.approvalQueueIDs) { mine, _ in mine }
        clarifySessions.merge(predecessor.clarifySessions) { mine, _ in mine }
        // A reply held while it could still be a silence marker goes on
        // being held here, as its next delta arrives on this client.
        silenceMarkerFilter = predecessor.silenceMarkerFilter
        predecessor.silenceMarkerFilter.reset()
        isConnected = true
        hasDropped = false
        lastDropDescription = nil
        ownCloseCause = nil
        // The same socket: it has been open since the predecessor opened it.
        socketOpenedAt = predecessor.socketOpenedAt
        startKeepalive(for: socket)
        // The gateway's last frame on this socket, not the switch: the
        // keepalive's quiet time and a drop's "nothing heard for" go on
        // from it. After startKeepalive, whose reset this replaces.
        lastInboundAt = predecessor.lastInboundAt
        // A receive already waiting on the socket (URLSession's can't be
        // called off) brings its frame here, and this client reads on from
        // it; a second receive could take a frame out of turn.
        if predecessor.isReceiving || predecessor.awaitsHandedOnFrame {
            awaitsHandedOnFrame = true
        } else {
            receiveTask = Task { [weak self] in
                await self?.receiveLoop(on: socket)
            }
        }
    }

    /// The client this one handed its socket to. Held while this client's
    /// last receive waits, so its frame always finds the client holding
    /// the socket, however many switches ago it was handed on.
    private var socketSuccessor: HermesClient?
    /// The client this one handed its socket to, kept after its last
    /// receive ends (unlike `socketSuccessor`): a carried request's resend
    /// goes where the socket is now (`socketHolder`).
    private var handedSocketTo: HermesClient?

    /// The client holding the socket this one handed on, however many
    /// switches ago; this client when it handed nothing on.
    var socketHolder: HermesClient {
        var holder = self
        var seen: Set<ObjectIdentifier> = [ObjectIdentifier(self)]
        while let next = holder.handedSocketTo, seen.insert(ObjectIdentifier(next)).inserted { holder = next }
        return holder
    }
    /// Set while a predecessor's receive is still waiting on this client's
    /// socket: its frame comes here, then this client reads on.
    private var awaitsHandedOnFrame = false
    /// A receive loop is running: its receive may be waiting on the socket.
    private var isReceiving = false

    /// The successor, let go once this client's last receive has ended.
    private func takeSocketSuccessor() -> HermesClient? {
        defer { socketSuccessor = nil }
        return socketSuccessor
    }

    /// A frame read on `socket` by a client it was handed on from: the
    /// client holding it now handles it and reads on.
    private func receiveHandedOn(_ frame: DecodedFrame, on socket: any HermesWebSocket) {
        guard self.socket === socket else {
            socketSuccessor?.receiveHandedOn(frame, on: socket)
            return
        }
        guard awaitsHandedOnFrame else { return }
        awaitsHandedOnFrame = false
        lastInboundAt = Date()
        handleMessage(frame)
        guard self.socket === socket else { return }
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(on: socket)
        }
    }

    /// The receive a predecessor still had waiting on `socket` failed.
    private func receiveFailedHandedOn(on socket: any HermesWebSocket, error: Error) {
        guard self.socket === socket else {
            socketSuccessor?.receiveFailedHandedOn(on: socket, error: error)
            return
        }
        awaitsHandedOnFrame = false
        receiveFailed(on: socket, error: error)
    }

    /// The `/api/ws` upgrade for `ticket`: proxy headers first, then what
    /// the selected dashboard's authorizer adds (its own session cookies, or
    /// a native sign-in's bearer).
    private func upgradeRequest(ticket: String, generation: UInt64) async throws -> URLRequest {
        let url: URL
        do {
            url = try ConnectionURLPolicy.webSocketURL(
                baseURL: connection.baseUrl,
                path: "/api/ws",
                queryItems: [URLQueryItem(name: "ticket", value: ticket)]
            )
        } catch {
            throw HermesError.invalidUrl
        }
        var request = URLRequest(url: url)
        request = request.applyingProxyHeaders(cloudflare: cloudflareAccess)
        // Lets the notifier plugin tell Conduit's opens from Desktop's (#454).
        request.setValue("conduit", forHTTPHeaderField: "X-Conduit-Client")
        // Which Conduit: the plugin notes the apps that reach a host (OtherAppOffer).
        request.setValue(OtherAppOffer.platform, forHTTPHeaderField: OtherAppOffer.platformHeader)
        guard let requestAuthorizer else { return request }
        let authorized = try await requestAuthorizer.authorizeUpgrade(request)
        try ensureCurrentConnect(generation)
        return authorized
    }

    private func ensureCurrentConnect(_ generation: UInt64) throws {
        guard generation == connectGeneration, !closedIntentionally else {
            throw HermesError.connectionClosed
        }
    }

    private func openSocket(with request: URLRequest, generation: UInt64) async throws -> any HermesWebSocket {
        try ensureCurrentConnect(generation)
        let transport = transportFactory()
        self.transport = transport
        let socket = transport.makeSocket(
            request: request,
            onOpen: { [weak self] socket in Task { @MainActor in self?.didOpen(socket) } },
            onCloseBeforeOpen: { [weak self] socket in Task { @MainActor in self?.didClose(socket) } }
        )
        self.socket = socket
        socket.resume()
        try await waitForSocketOpen(socket)
        return socket
    }

    // MARK: - Keepalive

    /// Conduit went off screen (true) or came back (false). Off screen the
    /// socket only stays open while audio keeps the app running, and
    /// nothing on screen waits on it: the keepalive pings less often.
    func setKeepaliveBackgrounded(_ backgrounded: Bool) {
        guard backgrounded != keepaliveBackgrounded else { return }
        keepaliveBackgrounded = backgrounded
        if let socket, keepaliveTask != nil { startKeepaliveLoop(for: socket) }
    }

    private var currentKeepaliveInterval: TimeInterval? {
        keepaliveBackgrounded ? backgroundKeepaliveInterval : keepaliveInterval
    }

    private func startKeepalive(for socket: any HermesWebSocket) {
        stopKeepalive()
        guard let interval = keepaliveInterval, interval > 0 else { return }
        lastInboundAt = Date()
        startKeepaliveLoop(for: socket)
    }

    /// The network path changed and is usable (AppState hears it from the
    /// app's one path monitor). A change (Wi-Fi to cellular, the VPN tunnel
    /// coming back) usually leaves the old TCP connection dead: check it at
    /// once instead of at the next quiet interval.
    func networkPathChanged() {
        guard monitorsPath, keepaliveTask != nil, let socket else { return }
        Task { @MainActor [weak self] in await self?.probe(socket) }
    }

    /// Sleeps until the socket has been quiet for the interval, then pings.
    /// Any frame from the gateway pushes the deadline back, so a busy socket
    /// is never pinged and a quiet one wakes once per interval.
    private func startKeepaliveLoop(for socket: any HermesWebSocket) {
        keepaliveTask?.cancel()
        guard let interval = currentKeepaliveInterval, interval > 0 else { return }
        // Spelled out though Task inherits it here: the loop reads socket
        // state, which lives on the main actor.
        // `self` is weak across the sleeps: a released client ends the loop
        // instead of living until the next deadline.
        keepaliveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let remaining = self?.keepaliveQuietTimeLeft(on: socket, interval: interval) else { return }
                if remaining > 0 {
                    // A little past the deadline, so a wake a hair early
                    // doesn't sleep a second time.
                    try? await Task.sleep(for: .seconds(remaining + 0.05))
                    continue
                }
                guard !Task.isCancelled,
                      let stillQuiet = await self?.keepaliveProbe(socket, interval: interval) else { return }
                // A probe already under way returns without a ping: wait an
                // interval rather than spin.
                if stillQuiet { try? await Task.sleep(for: .seconds(interval)) }
            }
        }
    }

    /// How long until the socket has been quiet for `interval`, or nil once
    /// it is no longer this client's socket.
    private func keepaliveQuietTimeLeft(on socket: any HermesWebSocket, interval: TimeInterval) -> TimeInterval? {
        guard self.socket === socket else { return nil }
        // A frame still being written: a ping would wait behind it and look
        // lost, closing the socket under the upload. Look again later.
        if !requestsBeingWritten.isEmpty { return interval }
        return interval - Date().timeIntervalSince(lastInboundAt)
    }

    /// Pings a quiet socket. An answered ping stamps `lastInboundAt`; a lost
    /// one closes the socket, which ends the loop. Returns whether the socket
    /// is still quiet, or nil once it is no longer this client's.
    private func keepaliveProbe(_ socket: any HermesWebSocket, interval: TimeInterval) async -> Bool? {
        guard self.socket === socket else { return nil }
        await probe(socket)
        return Date().timeIntervalSince(lastInboundAt) >= interval
    }

    private func stopKeepalive() {
        keepaliveTask?.cancel()
        keepaliveTask = nil
    }

    /// Pings the gateway, once more if the first goes unanswered, and closes
    /// the socket when neither does. Closing fails the receive loop, which
    /// reports the disconnect so AppState reconnects as for any other drop.
    private func probe(_ socket: any HermesWebSocket) async {
        guard !isProbing, self.socket === socket, !closedIntentionally else { return }
        // Behind a large frame still being written the pings can't be
        // answered in time (#1265). A path change that really killed the
        // connection fails the write itself, and the request's own budget
        // answers for the socket meanwhile.
        guard requestsBeingWritten.isEmpty else { return }
        isProbing = true
        defer { isProbing = false }
        let probeStarted = Date()
        for _ in 0..<2 {
            do {
                try await ping(timeout: keepalivePingTimeout)
                return
            } catch HermesError.connectionClosed, HermesError.notConnected {
                return
            } catch {
                guard self.socket === socket, !closedIntentionally else { return }
                // Any frame since the probe began proves the socket alive.
                if lastInboundAt > probeStarted { return }
            }
        }
        guard self.socket === socket, !closedIntentionally, requestsBeingWritten.isEmpty else { return }
        logger.error("Keepalive ping unanswered twice; closing the socket")
        ownCloseCause = "keepalive pings unanswered"
        socket.cancel(with: .goingAway, reason: nil)
    }

    private func waitForSocketOpen(_ socket: any HermesWebSocket) async throws {
        // The prior continuation (if any) is already resumed by connect()'s
        // teardown before we reach here, so just install this one.
        let socketID = ObjectIdentifier(socket)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                openContinuation = continuation
                guard !Task.isCancelled else {
                    failSocketOpen(socket, error: CancellationError())
                    return
                }
                openTimeoutTask?.cancel()
                openTimeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(15))
                    guard !Task.isCancelled else { return }
                    self?.failSocketOpen(socket, error: HermesError.timeout(AppLocalization.string("WebSocket connection", table: .connection)))
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let current = self.socket, ObjectIdentifier(current) == socketID else { return }
                self.failSocketOpen(current, error: CancellationError())
            }
        }
    }

    private func didOpen(_ socket: any HermesWebSocket) {
        guard self.socket === socket, !socketHasOpened else { return }
        socketHasOpened = true
        openTimeoutTask?.cancel()
        openTimeoutTask = nil
        openContinuation?.resume()
        openContinuation = nil
    }

    private func didClose(_ socket: any HermesWebSocket) {
        guard self.socket === socket, !socketHasOpened else { return }
        // A refused upgrade says why through its status and, for a redirect
        // (never followed), where it pointed: a sign-in wants a browser
        // session. Anything else stays a closed connection for the
        // reconnect path.
        let refusal = DashboardSocketHandshakeError.failure(
            status: transport?.handshakeStatus(for: socket),
            redirectTarget: transport?.refusedRedirectTarget(for: socket),
            dashboardURL: connection.baseUrl
        )
        failSocketOpen(socket, error: refusal ?? HermesError.connectionClosed)
    }

    private func failSocketOpen(_ socket: any HermesWebSocket, error: Error) {
        guard self.socket === socket, !socketHasOpened else { return }
        openTimeoutTask?.cancel()
        openTimeoutTask = nil
        socket.cancel(with: .goingAway, reason: nil)
        self.socket = nil
        transport?.invalidate()
        transport = nil
        isConnected = false
        openContinuation?.resume(throwing: error)
        openContinuation = nil
    }

    private func receiveLoop(on socket: any HermesWebSocket) async {
        guard self.socket === socket else { return }
        isReceiving = true
        defer { isReceiving = false }

        while !Task.isCancelled {
            do {
                let message = try await socket.receive()
                // A reconnect replaces `self.socket`; if this loop has been
                // superseded, drop the frame rather than dispatch it —
                // `handleMessage` has no identity check of its own and could
                // otherwise fire `onEvent`/resolve pending RPCs for the new
                // connection. Same guard the catch uses below. A socket
                // handed to another profile's client goes on there, frame
                // and all.
                guard self.socket === socket else {
                    if let next = takeSocketSuccessor(), let data = Self.frameData(message) {
                        next.receiveHandedOn(await Self.decodeInBackground(data), on: socket)
                    }
                    break
                }
                lastInboundAt = Date()
                guard let data = Self.frameData(message) else { continue }
                let frame: DecodedFrame
                if data.count >= Self.backgroundDecodeThreshold {
                    // A big frame (a resume, a history page, a tool's
                    // output, often from a chat in the background) is read
                    // off the main actor so it can't stall a scroll. The
                    // loop waits for it, so frames still apply in order.
                    frame = await Self.decodeInBackground(data)
                    guard self.socket === socket else {
                        takeSocketSuccessor()?.receiveHandedOn(frame, on: socket)
                        break
                    }
                } else {
                    frame = DecodedFrame(data)
                }
                handleMessage(frame)
            } catch {
                // Socket closed or errored
                logger.error("WebSocket receive failed: \(LogRedaction.message(error), privacy: .public)")
                // Only tear down if this loop still owns the current socket.
                // A reconnect replaces `self.socket` and spawns a new loop; an
                // unguarded late catch from the superseded loop would mark the
                // healthy new connection disconnected and fail its in-flight
                // RPCs. didOpen/didClose/failSocketOpen guard the same way.
                // A socket handed on fails for the client holding it.
                guard self.socket === socket else {
                    takeSocketSuccessor()?.receiveFailedHandedOn(on: socket, error: error)
                    break
                }
                receiveFailed(on: socket, error: error)
                break
            }
        }
    }

    nonisolated private static func frameData(_ message: URLSessionWebSocketTask.Message) -> Data? {
        switch message {
        case .data(let bytes): return bytes
        case .string(let text): return Data(text.utf8)
        @unknown default: return nil
        }
    }

    private func receiveFailed(on socket: any HermesWebSocket, error: Error) {
        guard self.socket === socket else { return }
        lastDropDescription = Self.dropDescription(
            ownCause: ownCloseCause,
            closeCode: socket.closeCode,
            error: error,
            quietFor: Date().timeIntervalSince(lastInboundAt)
        )
        ownCloseCause = nil
        isConnected = false
        hasDropped = true
        stopKeepalive()
        // No response can ever arrive on a dead socket; failing the
        // in-flight requests here keeps awaiting UI from hanging for
        // the remainder of each request's timeout.
        failAllPendingRequests(with: HermesError.connectionClosed)
        // Drop the dead socket: its `closeCode` stays `.invalid` after
        // a receive error, so leaving it installed would let `rpc`
        // re-issue against it and hang until its own timeout.
        self.socket = nil
        hasReadGatewayReady = false
        if !closedIntentionally {
            onDisconnected?()
        }
    }

    /// Who ended a dropped socket, for the connection timeline: this
    /// client's keepalive, the gateway's close and its code (1011 is the
    /// dashboard's own ping going unanswered, 1001 the dashboard going
    /// away), or the network's error. Then how long nothing had come from
    /// the gateway: a long quiet points at the path, a short one at the
    /// host. Never server text or hosts.
    nonisolated static func dropDescription(
        ownCause: String?,
        closeCode: URLSessionWebSocketTask.CloseCode,
        error: Error?,
        quietFor: TimeInterval
    ) -> String {
        let cause: String
        if let ownCause {
            cause = ownCause
        } else if closeCode != .invalid {
            cause = "closed by the gateway, code \(closeCode.rawValue)"
        } else if let error {
            cause = "network: \(ConnectionTimeline.summary(of: error))"
        } else {
            cause = "receive ended"
        }
        return "\(cause); nothing heard for \(ConnectionTimeline.seconds(quietFor))"
    }

    /// Frames this size or larger are decoded off the main actor. Stream
    /// deltas and RPC acks are far smaller and stay on the fast path.
    static let backgroundDecodeThreshold = 16 * 1024

    nonisolated private static func decodeInBackground(_ data: Data) async -> DecodedFrame {
        DecodedFrame(data)
    }

    private func handleMessage(_ frame: DecodedFrame) {
        guard let json = frame.response else {
            logger.error("Dropped undecodable inbound WebSocket frame (\(frame.byteCount) bytes)")
            return
        }

        // Server→client request: carries both `method` and `id`. It must be
        // routed before response matching — it is not an answer to any of
        // this client's requests, and an integer id could otherwise collide
        // with (and wrongly settle) one of them.
        if let method = json.method, method != "event", let requestID = json.id {
            // Hermes mints string ids only (like the reference client, any
            // other id is ignored — never answered, never matched to a
            // pending RPC of ours).
            guard case .string = requestID else {
                logger.debug("Ignored server request \(method, privacy: .public) with a non-string id")
                return
            }
            handleServerRequest(id: requestID, method: method, params: json.params?.objectValue ?? [:])
            return
        }

        // Handle RPC response (has id, no method)
        if json.method == nil, let requestID = json.id {
            guard case .int(let id) = requestID,
                  let pending = pending.removeValue(forKey: id) else {
                logger.debug("Received unmatched RPC response id \(String(describing: requestID.wireValue), privacy: .public)")
                return
            }
            logger.notice("Received RPC response id \(id)")
            pending.timer?.invalidate()
            if var error = json.error {
                error.method = pending.method
                pending.continuation.resume(throwing: error)
            } else {
                pending.continuation.resume(returning: json.result ?? .null)
            }
            return
        }

        // Handle stream event notification
        if json.method == "event", let params = json.params {
            let eventObject = params.objectValue
            noteAuthorityFences(fromEvent: eventObject)
            noteReplaySequence(fromEvent: eventObject)
            switch eventObject?["type"]?.stringValue {
            case "gateway.ready":
                let ready = eventObject?["payload"]?.objectValue
                speaksSessionAuthority = ready?["session_authority"]?.boolValue == true
                sendsChangeEvents = ready?["change_events"]?.boolValue == true
                noteGatewayReady()
                advertiseClientCapabilities()
            case "request.cancel":
                // Bookkeeping only: the request is closed whatever the
                // reason. What the card shows is decided by the event.
                let payload = eventObject?["payload"]?.objectValue
                if let id = payload?["id"]?.stringValue {
                    if openServerRequestIDs.contains(id) {
                        // A screen install's password card, if this was one, goes.
                        NotificationCenter.default.post(name: .hermesDisplaySudoCancelled, object: self,
                                                        userInfo: ["request_id": id])
                    }
                    openServerRequestIDs.remove(id)
                    pendingDisplaySudo.removeValue(forKey: id)
                    authorityPrompts.removeValue(forKey: id)
                    authorityPromptSessions.removeValue(forKey: id)
                    if let session = clarifySessions.removeValue(forKey: id),
                       (eventObject?["session_id"]?.stringValue ?? "").isEmpty,
                       var patched = eventObject {
                        patched["session_id"] = .string(session)
                        handleStreamEvent(params: .object(patched))
                        return
                    }
                    if let approval = approvalQueueIDs.removeValue(forKey: id) {
                        let envelopeSession = eventObject?["session_id"]?.stringValue ?? ""
                        onEvent?(.approvalWithdrawn(
                            sessionId: envelopeSession.isEmpty ? approval.sessionId : envelopeSession,
                            requestId: approval.queueID,
                            reason: payload?["reason"]?.stringValue ?? ""
                        ))
                    }
                }
            case let type? where type.hasPrefix("display."):
                // A bot's screen (Bot Screen): its status, lease and install
                // log, for whichever screen view follows that profile.
                let payload = eventObject?["payload"]?.objectValue ?? [:]
                NotificationCenter.default.post(name: .hermesDisplayEvent, object: self,
                                                userInfo: ["type": type, "payload": payload])
                return
            default:
                break
            }
            if let event = frame.event {
                deliveringEventGeneration = Self.exactIntValue(eventObject?["execution_generation"])
                deliveringEventAdmissionID = speaksSessionAuthority ? eventObject?["admission_id"]?.stringValue : nil
                deliveringTurnFailure = frame.turnFailure
                for shown in silenceMarkerFilter.filter(event) {
                    onEvent?(shown)
                }
                deliveringEventGeneration = nil
                deliveringEventAdmissionID = nil
                deliveringTurnFailure = nil
            }
        } else {
            logger.debug("Received non-event WebSocket notification without an RPC id")
        }
    }

    // MARK: - Server→client requests

    /// Tells the gateway, once per connection, that this client answers
    /// server→client JSON-RPC requests. Hermes (#112548) never sends an
    /// approval / clarify / sudo / secret request to a WebSocket client that
    /// has not said so: it withdraws the approval ("the attached client
    /// cannot answer approval requests") and the command is blocked. Sent on
    /// `gateway.ready`, which the gateway writes first on every new socket.
    /// A gateway that predates server requests answers -32601; ignored.
    ///
    /// Ordering: nothing waits for this before `session.resume`, and nothing
    /// needs to. The gateway computes a resume's `open_requests` whatever the
    /// client advertised, and those replays arrive in the resume response.
    /// The capability only gates *new* live requests, and it goes out on the
    /// first frame of the connection, like the reference `json-rpc-channel`.
    private func advertiseClientCapabilities() {
        guard let socket = self.socket, advertisedSocket !== socket else { return }
        advertisedSocket = socket
        capabilityReplyPending = true
        Task { @MainActor [weak self] in
            guard let self, self.socket === socket else { return }
            do {
                let result = try await self.rpc("client.capabilities", params: ["server_requests": true], scoped: false)
                guard self.socket === socket else { return }
                self.backendCountsDeclines = result.objectValue?["declines_not_shown"]?.boolValue == true
                self.logger.notice("Advertised server_requests capability")
            } catch {
                self.logger.notice("client.capabilities not accepted: \(LogRedaction.message(error), privacy: .public)")
                // Let a later gateway.ready on this socket try again.
                if self.advertisedSocket === socket { self.advertisedSocket = nil }
            }
            guard self.socket === socket else { return }
            self.capabilityReplyPending = false
            let deferred = self.deferredWindowOwnedDeclines
            self.deferredWindowOwnedDeclines = []
            if self.backendCountsDeclines {
                for id in deferred {
                    self.writeServerRequestReply(id: .string(id), error: (Self.notShownCode, "no Conduit window shows this session"))
                }
            }
        }
    }

    /// One inbound server→client request (`tui_gateway/server_requests.py`).
    ///
    /// - `approval` becomes the existing approval card. Its params carry the
    ///   approval queue's own `request_id`, and the card still answers through
    ///   `approval.respond`: resolving the queue entry makes the gateway
    ///   withdraw this request itself (`request.cancel`, reason `resolved`),
    ///   so no response frame is written for it.
    /// - `clarify` becomes the existing clarify card keyed by the server
    ///   request id; `respondToClarification` answers it with a response
    ///   frame (single question) or `clarify.lock` (batch questions).
    /// - `sudo`, `secret`, `vault.unlock_prompt`, `vault.save_login` and
    ///   `vault.code` become an input card; `respondToInputPrompt` answers
    ///   `{value}` ('' = skip).
    /// - Everything else (desktop-only bridges) has no UI here and is
    ///   declined, so the tool fails fast instead of waiting out its
    ///   deadline.
    private func handleServerRequest(id: JsonRpcID, method: String, params: [String: AnyCodable]) {
        guard case .string(let requestID) = id, !requestID.isEmpty else { return }
        let sessionId = params["session_id"]?.stringValue ?? ""
        logger.notice("Received server request \(method, privacy: .public) id \(requestID, privacy: .public)")
        switch method {
        case "approval":
            guard let activity = MessageNormalizer.approvalActivity(from: params, sessionId: sessionId) else {
                writeServerRequestReply(id: id, error: (Self.invalidParamsCode, "approval request without a session"))
                return
            }
            openServerRequestIDs.insert(requestID)
            if let queueID = activity.requestId {
                approvalQueueIDs[requestID] = (queueID, sessionId)
            }
            onEvent?(.approval(sessionId: sessionId, activity: activity))
        case "clarify":
            guard let activity = MessageNormalizer.pendingClarifyActivity(
                from: Self.clarifyPayload(serverRequestID: requestID, params: params)
            ) else {
                writeServerRequestReply(id: id, error: (Self.invalidParamsCode, "clarify request without a question"))
                return
            }
            openServerRequestIDs.insert(requestID)
            clarifySessions[requestID] = sessionId
            onEvent?(.clarify(sessionId: sessionId, activity: activity))
        case Self.displayInstallSudo:
            // The masked sudo password for a Bot Screen install this
            // connection started; the screen view asks for it.
            openServerRequestIDs.insert(requestID)
            let profileKey = params["profile_key"]?.stringValue ?? ""
            pendingDisplaySudo[requestID] = profileKey
            NotificationCenter.default.post(name: .hermesDisplaySudo, object: self, userInfo: [
                "request_id": requestID, "profile_key": profileKey
            ])
        case _ where InputPromptActivity.Kind(rawValue: method) != nil:
            guard let activity = InputPromptActivity.from(requestId: requestID, method: method, params: params) else {
                writeServerRequestReply(id: id, error: (Self.invalidParamsCode, "\(method) request without the fields its card needs"))
                return
            }
            openServerRequestIDs.insert(requestID)
            clarifySessions[requestID] = sessionId
            onEvent?(.inputPrompt(sessionId: sessionId, activity: activity))
        default:
            declineServerRequest(id: id, method: method)
        }
    }

    /// Methods this client presents (anything else is declined).
    static func handlesServerRequest(_ method: String) -> Bool {
        method == "clarify" || method == "approval" || method == displayInstallSudo
            || InputPromptActivity.Kind(rawValue: method) != nil
    }

    /// Bot Screen's package install asks for the host's sudo password.
    static let displayInstallSudo = "display.install.sudo"

    /// Requests only the Hermes Desktop window showing the session can
    /// answer (`server_requests.py`, "window-owned bridges").
    static let windowOwnedServerRequests: Set<String> = [
        "preview.read", "preview.act", "terminal.read", "window.read", "tour"
    ]

    /// Declines a request this client has no UI for, so the tool fails fast
    /// instead of waiting out its deadline. A window-owned request gets the
    /// 4404 "not shown here" decline, which settles only once every attached
    /// client declined — a -32601 would settle it at once and take it away
    /// from a Desktop window on the same session. A gateway that does not
    /// count declines would settle on any error, so there it gets none
    /// (reference: `apps/shared/src/json-rpc-channel.ts`).
    private func declineServerRequest(id: JsonRpcID, method: String) {
        if Self.windowOwnedServerRequests.contains(method) {
            guard backendCountsDeclines else {
                // Until the capability reply says whether declines are
                // counted, hold the decline rather than drop it.
                if capabilityReplyPending, case .string(let requestID) = id {
                    deferredWindowOwnedDeclines.append(requestID)
                }
                return
            }
            writeServerRequestReply(id: id, error: (Self.notShownCode, "no Conduit window shows this session"))
        } else {
            writeServerRequestReply(id: id, error: (Self.methodNotFoundCode, "no handler for server request: \(method)"))
        }
    }

    /// The legacy `clarify.request` payload shape for a `clarify` server
    /// request: its params, keyed by the server request id (which the
    /// response frame and `clarify.lock` both address).
    static func clarifyPayload(serverRequestID: String, params: [String: AnyCodable]) -> [String: AnyCodable] {
        var payload = params
        payload["request_id"] = .string(serverRequestID)
        return payload
    }

    /// Whether `requestId` names a server→client request rather than a
    /// legacy `clarify.request` id. Hermes mints `srq-<hex>` ids; the prefix
    /// check covers a card restored before this connection saw the request.
    func isServerRequestID(_ requestId: String) -> Bool {
        openServerRequestIDs.contains(requestId) || requestId.hasPrefix("srq-")
    }

    /// Every `clarify` entry of a resume's `open_requests`, oldest first, as
    /// legacy clarify payloads (locked batch answers ride `answers`).
    static func openClarifyPayloads(in openRequests: AnyCodable?) -> [[String: AnyCodable]] {
        (openRequests?.arrayValue ?? []).compactMap { entry in
            guard let object = entry.objectValue,
                  object["method"]?.stringValue == "clarify",
                  let id = object["id"]?.stringValue, !id.isEmpty else { return nil }
            return clarifyPayload(serverRequestID: id, params: object["params"]?.objectValue ?? [:])
        }
    }

    static func openRequestIDs(in openRequests: AnyCodable?) -> [String] {
        (openRequests?.arrayValue ?? []).compactMap { entry in
            guard let object = entry.objectValue,
                  let method = object["method"]?.stringValue,
                  method == "clarify" || method == "approval"
                      || InputPromptActivity.Kind(rawValue: method) != nil,
                  let id = object["id"]?.stringValue, !id.isEmpty else { return nil }
            return id
        }
    }

    static let methodNotFoundCode = -32601
    static let notShownCode = 4404
    static let invalidParamsCode = -32602

    private func serverRequestReplyText(id: JsonRpcID, result: [String: Any]?, error: (code: Int, message: String)?) -> String? {
        var frame: [String: Any] = ["jsonrpc": "2.0", "id": id.wireValue]
        if let error {
            frame["error"] = ["code": error.code, "message": error.message]
        } else {
            frame["result"] = result ?? [:]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: frame) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Fire-and-forget reply (used for declines): the gateway withdraws the
    /// request itself if the frame is lost with the socket.
    private func writeServerRequestReply(id: JsonRpcID, error: (code: Int, message: String)) {
        guard let socket, socket.closeCode == .invalid, isConnected,
              let text = serverRequestReplyText(id: id, result: nil, error: error) else { return }
        socket.send(.string(text)) { [weak self] sendError in
            if let sendError {
                self?.logger.error("Server request reply failed: \(LogRedaction.message(sendError), privacy: .public)")
            }
        }
    }

    /// Answers an open server request with `result`. Throws when the frame
    /// cannot be written so the card can offer a retry; the gateway sends no
    /// acknowledgement for a response frame.
    private func sendServerRequestResult(id requestID: String, result: [String: Any]) async throws {
        guard let socket, socket.closeCode == .invalid, isConnected else {
            throw HermesError.notConnected
        }
        guard let text = serverRequestReplyText(id: .string(requestID), result: result, error: nil) else {
            throw HermesError.invalidResponse
        }
        // Bounded like rpc(): a send completion that never fires must not
        // leave the card submitting forever.
        let once = ResumeOnce()
        let deadline = Self.requestTimeout
        var deadlineTask: Task<Void, Never>?
        defer { deadlineTask?.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            deadlineTask = Task {
                try? await Task.sleep(for: .seconds(deadline))
                guard !Task.isCancelled, once.claim() else { return }
                continuation.resume(throwing: HermesError.timeout("server request reply"))
            }
            socket.send(.string(text)) { error in
                guard once.claim() else { return }
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        openServerRequestIDs.remove(requestID)
    }

    private func handleStreamEvent(params: AnyCodable) {
        if let event = StreamEventParser.parse(params: params) {
            deliveringTurnFailure = StreamEventParser.turnFailure(params: params)
            for shown in silenceMarkerFilter.filter(event) {
                onEvent?(shown)
            }
            deliveringTurnFailure = nil
        }
    }

    /// Whether a request could go out now: the gate `rpc` checks. False as
    /// soon as the socket closed, before the receive loop has reported it.
    var canSend: Bool {
        guard let socket else { return false }
        return socket.closeCode == .invalid && isConnected
    }

    /// The socket this client had failed under it, until it connects again:
    /// tells a connection that just dropped (before AppState's own
    /// handleDisconnect has run) from a client that never connected, which
    /// `canSend` alone can't (issue 2496).
    private(set) var hasDropped = false

    #if DEBUG
    func setDroppedForTesting(_ dropped: Bool) { hasDropped = dropped }
    /// As if `gateway.ready` named the session authority (the Webapp).
    func setSessionAuthorityForTesting(_ authority: Bool) { speaksSessionAuthority = authority }
    #endif

    func disconnect() {
        closedIntentionally = true
        silenceMarkerFilter.reset()
        stopKeepalive()
        receiveTask?.cancel()
        receiveTask = nil
        openTimeoutTask?.cancel()
        openTimeoutTask = nil
        openContinuation?.resume(throwing: HermesError.connectionClosed)
        openContinuation = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        transport?.invalidate()
        transport = nil
        isConnected = false
        failAllPendingRequests(with: HermesError.connectionClosed)
        hasReadGatewayReady = false
    }

    private func failAllPendingRequests(with error: Error) {
        // The socket is gone, and its frames with it.
        requestsBeingWritten.removeAll()
        resolveGatewayReadyWaiters(.failure(error))
        for (_, request) in pending {
            request.timer?.invalidate()
            request.continuation.resume(throwing: error)
        }
        pending.removeAll()
    }

    private func noteGatewayReady() {
        hasReadGatewayReady = true
        resolveGatewayReadyWaiters(.success(()))
    }

    private func resolveGatewayReadyWaiters(_ result: Result<Void, Error>) {
        for id in Array(gatewayReadyWaiters.keys) {
            finishGatewayReadyWaiter(id, with: result)
        }
    }

    private func finishGatewayReadyWaiter(_ id: UUID, with result: Result<Void, Error>) {
        guard let waiter = gatewayReadyWaiters.removeValue(forKey: id) else { return }
        waiter.deadline.cancel()
        waiter.continuation.resume(returning: result)
    }

    /// Waits for this socket's `gateway.ready` so a create that needs the
    /// server's shape (its `request_id`) is built for the right one (#5019).
    /// A drop fails the wait; a host that never sends the ready times out.
    private func waitForGatewayReady() async -> Result<Void, Error> {
        if hasReadGatewayReady { return .success(()) }
        guard socket != nil, isConnected else { return .failure(HermesError.notConnected) }
        let id = UUID()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<Void, Error>, Never>) in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .failure(CancellationError()))
                    return
                }
                let deadline = Task { [weak self, gatewayReadyTimeout] in
                    try? await Task.sleep(for: gatewayReadyTimeout)
                    guard !Task.isCancelled else { return }
                    self?.finishGatewayReadyWaiter(id, with: .failure(HermesError.timeout("gateway.ready")))
                }
                gatewayReadyWaiters[id] = GatewayReadyWaiter(continuation: continuation, deadline: deadline)
            }
        }, onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                self?.finishGatewayReadyWaiter(id, with: .failure(CancellationError()))
            }
        })
    }

    // MARK: - RPC

    private func rpc(
        _ method: String,
        params: [String: Any]? = nil,
        timeout: TimeInterval = requestTimeout,
        scoped: Bool = true
    ) async throws -> AnyCodable {
        // Require both a live socket and a completed handshake. A receive
        // error leaves the socket installed with `closeCode == .invalid`, so
        // closeCode alone would let an RPC ride a dead socket to its timeout.
        guard let socket, socket.closeCode == .invalid, isConnected else {
            throw HermesError.notConnected
        }

        let id = incrementRequestId()
        let scopedParams = scoped ? scopeParams(params) : (params?.isEmpty == false ? params : nil)
        let encodedParams = scopedParams?.mapValues { AnyCodable.from($0) }

        let request = JsonRpcRequest(id: id, method: method, params: encodedParams)
        let body = try JSONEncoder().encode(request)
        logger.notice("Sending RPC id \(id) method \(method, privacy: .public)")

        let sendWatch = AuthorityAnswerSend.watch
        let home = PendingRequestHome(self)
        let sentAt = Date()
        do {
            let answer = try await answerToRequest(
                id: id, method: method, body: body, timeout: timeout,
                sessionID: scopedParams?["session_id"] as? String,
                socket: socket, sendWatch: sendWatch, home: home
            )
            onRequestAnswered?(method, sentAt, nil)
            return answer
        } catch {
            onRequestAnswered?(method, sentAt, error)
            throw error
        }
    }

    /// Writes one request's frame and waits for its answer, its timeout or
    /// its cancellation.
    private func answerToRequest(
        id: Int,
        method: String,
        body: Data,
        timeout: TimeInterval,
        sessionID: String?,
        socket: any HermesWebSocket,
        sendWatch: SendWatch?,
        home: PendingRequestHome
    ) async throws -> AnyCodable {
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    // Never written: an answer isn't recorded as possibly taken.
                    sendWatch?.unwritten = true
                    continuation.resume(throwing: CancellationError())
                    return
                }

                // Timeout — scheduled in `.common` so tracking (scrolling)
                // never stalls RPC expiry.
                let timer = Timer(timeInterval: timeout, repeats: false) { _ in
                    Task { @MainActor in
                        home.client?.requestsBeingWritten.remove(id)
                        if let pending = home.client?.pending.removeValue(forKey: id) {
                            pending.continuation.resume(throwing: HermesError.timeout(method))
                        }
                    }
                }
                RunLoop.main.add(timer, forMode: .common)

                pending[id] = PendingRequest(
                    continuation: continuation,
                    timer: timer,
                    method: method,
                    sessionID: sessionID,
                    isCallRequest: CallRequestScope.isCallRequest,
                    home: home
                )

                // Hermes' established React Native client uses WebSocket text
                // frames (`socket.send(JSON.stringify(...))`). The gateway accepts
                // the connection but does not dispatch binary JSON-RPC frames.
                let text = String(decoding: body, as: UTF8.self)
                let isLarge = body.count >= Self.largeFrameBytes
                if isLarge { requestsBeingWritten.insert(id) }
                socket.send(.string(text)) { [weak self] error in
                    if isLarge { Task { @MainActor in self?.requestsBeingWritten.remove(id) } }
                    if let error {
                        self?.logger.error("RPC send failed for \(method, privacy: .public): \(LogRedaction.message(error), privacy: .public)")
                        Task { @MainActor in
                            if let pending = home.client?.pending.removeValue(forKey: id) {
                                pending.timer?.invalidate()
                                sendWatch?.unwritten = true
                                pending.continuation.resume(throwing: error)
                            }
                        }
                    }
                }
            }
        }, onCancel: {
            Task { @MainActor in
                home.client?.cancelPendingRequest(id: id)
            }
        })
    }

    private func cancelPendingRequest(id: Int) {
        // A cancelled request's frame may still be going out: it stays in
        // `requestsBeingWritten` until the socket says the write is through,
        // or at most an upload's minimum budget, as its own timer is gone.
        if requestsBeingWritten.contains(id) {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Self.minimumUploadTimeout))
                self?.requestsBeingWritten.remove(id)
            }
        }
        guard let pending = pending.removeValue(forKey: id) else { return }
        pending.timer?.invalidate()
        pending.continuation.resume(throwing: CancellationError())
    }

    private func incrementRequestId() -> Int {
        requestId += 1
        return requestId
    }

    private func scopeParams(_ params: [String: Any]?) -> [String: Any]? {
        var params = params ?? [:]
        // The client's profile is the DEFAULT scope; a caller-supplied
        // `profile` is explicit intent (Bot Mode addresses another profile's
        // registry) and always wins. A request about a chat opened under
        // another profile (a Bot Chat, another profile's chat) names that
        // one, whether it names the chat as `session_id` or, as a connect
        // card's answer does, as its `owner` (a session owner).
        let chatSessionId = params["session_id"] as? String
            ?? (params["owner"] as? [String: Any])?["session_id"] as? String
        if params["profile"] == nil,
           let sessionId = chatSessionId,
           let owner = sessionProfiles[sessionId] {
            params["profile"] = owner
        } else if params["profile"] == nil, let profile, profile != "default" {
            params["profile"] = profile
        }
        return params.isEmpty ? nil : params
    }

    /// Records the profile `ids` were opened or made under, when it is
    /// another than the client's own; the client's own (or none) forgets
    /// them, so they take the client's scope again. A resume that names no
    /// profile (nil or blank) keeps the one it was sent to.
    func noteSessionProfile(_ profile: String?, for ids: [String?]) {
        let named = profile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let own = (self.profile ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let isOwn = named.isEmpty
            || named.caseInsensitiveCompare(own.isEmpty ? "default" : own) == .orderedSame
        for case let id? in ids {
            let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            if isOwn {
                sessionProfiles.removeValue(forKey: id)
            } else {
                sessionProfiles[id] = named
            }
        }
    }

    /// The profile a request about `sessionId` names when it names none.
    func sessionProfile(for sessionId: String) -> String? {
        sessionProfiles[sessionId]
    }

    /// A fresh client on the same dashboard (a reconnect, a profile
    /// switch) takes the chats its predecessor knew were another
    /// profile's, so a Bot Chat not yet opened again still names its own.
    func inheritSessionProfiles(from predecessor: HermesClient) {
        sessionProfiles.merge(predecessor.sessionProfiles) { mine, _ in mine }
    }

    // MARK: - The session authority's shapes (#1618)

    /// One request as a server takes it: the authority has verbs of its
    /// own for some (`session.mutate` renames), so the method can change
    /// with the shape.
    private struct GatewayRequest {
        let method: String
        let params: [String: Any]?
    }

    /// Sends the request `build` makes for the server this socket reached.
    /// A request built before the socket's `gateway.ready` was read went in
    /// the dashboard's shape; the authority refuses that shape before it
    /// runs anything (an unknown key, a missing id, a verb it doesn't
    /// have), so a refusal that came back once the socket proved to be the
    /// authority's goes again, once, in the authority's shape. The one
    /// exception is `session.create`: since hermes-agent 6147d02961 the
    /// authority takes the dashboard's create frame (`cols`, `source:
    /// desktop`) as a create of its own. A create that must carry its
    /// `request_id` therefore waits for `gateway.ready` before it is built
    /// (see `createSession`) rather than relying on a refusal to reshape it.
    private func shapedRPC(
        timeout: TimeInterval = requestTimeout,
        _ build: (_ authority: Bool) throws -> GatewayRequest
    ) async throws -> AnyCodable {
        let authority = speaksSessionAuthority
        let request = try build(authority)
        do {
            return try await rpc(request.method, params: request.params, timeout: timeout)
        } catch let error as RpcError where !authority && speaksSessionAuthority && error.refusesShape {
            logger.notice("Resending \(request.method, privacy: .public) in the session authority's shape after \(LogRedaction.redactingURLs(error.message), privacy: .public)")
            let reshaped = try build(true)
            return try await rpc(reshaped.method, params: reshaped.params, timeout: timeout)
        }
    }

    /// A fence only moves forward: a replayed event can't take it back.
    private func noteAuthorityFences(sessionId: String?, generation: Int?, revision: Int?) {
        guard let sessionId, !sessionId.isEmpty else { return }
        if let generation {
            executionGenerations[sessionId] = max(generation, executionGenerations[sessionId] ?? generation)
        }
        if let revision {
            sessionRevisions[sessionId] = max(revision, sessionRevisions[sessionId] ?? revision)
        }
    }

    /// Every authority event names its session's running turn; an approval
    /// or clarify prompt is remembered by id for its answer.
    private func noteAuthorityFences(fromEvent event: [String: AnyCodable]?) {
        guard speaksSessionAuthority, let event,
              let sessionId = event["session_id"]?.stringValue else { return }
        // An event names the runtime id alone: its fences reach every name
        // a snapshot gave the chat, so a send by its stored id reads them.
        let ids = authorityIDs(of: sessionId)
        for id in ids {
            noteAuthorityFences(
                sessionId: id,
                generation: Self.exactIntValue(event["execution_generation"]),
                revision: nil
            )
        }
        switch event["type"]?.stringValue {
        case "approval.request", "clarify.request":
            notePrompt(event["payload"]?.objectValue, sessionId: sessionId,
                       askingGeneration: Self.exactIntValue(event["execution_generation"]))
        case "message.start":
            authorityRunningSessions.formUnion(ids)
        case "message.complete" where !StreamEventParser.isWithdrawnFromQueue(event):
            // The authority ends every turn with it, a failed one included
            // (its error card rides on it, run_turn_runner); it sends no
            // turn-ending `error` event.
            authorityRunningSessions.subtract(ids)
        case "session.info":
            noteLostTurn(event["payload"]?.objectValue?["pending"], sessionIds: Array(ids))
        default:
            break
        }
    }

    /// The names a snapshot gave each chat (the id asked for, its runtime
    /// id and its stored id's spellings, `snapshotSessionIDs`), so a fence
    /// an event or a control moves under one moves under all of them.
    private var authorityAliases: [String: Set<String>] = [:]

    /// A socket's worth of chats; past it the names start over, and a
    /// fence moves under the one id it's named by until the next snapshot.
    private static let authorityAliasCapacity = 1_024

    private func noteAuthorityAliases(_ ids: Set<String>) {
        guard ids.count > 1 else { return }
        // A chat's names noted again take no new room.
        let added = ids.filter { authorityAliases[$0] == nil }.count
        if authorityAliases.count + added > Self.authorityAliasCapacity { authorityAliases = [:] }
        let group = ids.reduce(into: ids) { group, id in group.formUnion(authorityAliases[id] ?? []) }
        for id in group { authorityAliases[id] = group }
    }

    /// `sessionId` and every other name a snapshot gave its chat.
    private func authorityIDs(of sessionId: String) -> Set<String> {
        authorityAliases[sessionId] ?? [sessionId]
    }

    /// The turn up to `generation` no longer runs, under every name of the
    /// chat: a name whose newer turn's start came meanwhile still runs.
    /// Nil ends whatever runs.
    private func endRunningTurn(of sessionId: String, through generation: Int?) {
        for id in authorityIDs(of: sessionId) {
            if let generation, let newest = executionGenerations[id], newest > generation { continue }
            authorityRunningSessions.remove(id)
        }
    }

    /// Chats this socket saw a turn start in and not yet end, kept from
    /// the stream and from snapshots' `running`. The authority admits a
    /// send into a running turn as the next turn, with the same receipt
    /// as an idle send, so this is what tells the two apart.
    private var authorityRunningSessions: Set<String> = []

    /// Chats whose queue, as this socket last read it, is held by a turn a
    /// gateway restart cut off (an `unknown` row, nothing started): a send
    /// there is admitted with the same receipt as any other, but it waits
    /// until someone discards that turn.
    private var authorityLostTurnSessions: Set<String> = []

    /// Whether `sessionId`'s queue is held by a cut-off turn, so a send
    /// admitted there waits rather than starts.
    func chatIsHeldByLostTurn(_ sessionId: String) -> Bool {
        speaksSessionAuthority && authorityLostTurnSessions.contains(sessionId)
    }

    private func noteLostTurn(_ pending: AnyCodable?, sessionIds: [String]) {
        guard let rows = QueuedPrompt.list(from: pending) else { return }
        let held = rows.contains { $0.status == .unknown } && !rows.contains { $0.status == .started }
        for id in sessionIds {
            if held { authorityLostTurnSessions.insert(id) } else { authorityLostTurnSessions.remove(id) }
        }
    }

    /// The turn the stream event `onEvent` is delivering belongs to, by the
    /// `execution_generation` it names: nil when it names none, as
    /// `hermes dashboard`'s events don't. Read while `onEvent` runs.
    private(set) var deliveringEventGeneration: Int?
    /// The error card's facts for the `message.complete` being delivered,
    /// when its turn ended on an error (`status: "error"`); nil otherwise.
    /// Read in `onEvent`, as `deliveringEventGeneration` is.
    private(set) var deliveringTurnFailure: TurnFailure?

    /// The queued message the stream event `onEvent` is delivering ran from
    /// (the authority's `admission_id`, on a turn's `message.start`): nil
    /// when it names none. Read while `onEvent` runs.
    private(set) var deliveringEventAdmissionID: String?

    /// The turn running in a chat, by its execution generation, as this
    /// socket last saw it: nil when none runs, or the server numbers none.
    func runningTurnGeneration(for sessionId: String) -> Int? {
        guard speaksSessionAuthority, authorityRunningSessions.contains(sessionId) else { return nil }
        return executionGenerations[sessionId]
    }

    private func notePrompt(_ prompt: [String: AnyCodable]?, sessionId: String, askingGeneration: Int? = nil) {
        guard let prompt, let id = prompt["prompt_id"]?.stringValue, !id.isEmpty else { return }
        authorityPromptSessions[id] = sessionId
        // Only the turn that asked (the prompt's own generation, else its
        // event's): a cached earlier turn's would be refused as stale and
        // read as ended. Without either, its answer reads the chat's resume.
        guard let generation = Self.exactIntValue(prompt["execution_generation"]) ?? askingGeneration else { return }
        authorityPrompts[id] = (sessionId: sessionId, generation: generation)
    }

    /// A snapshot (`session.create`, `session.resume`, `session.mutate`)
    /// carries both fences, and a resume the prompts still open.
    private func noteAuthorityFences(fromSnapshot object: [String: AnyCodable], sessionId: String) {
        guard speaksSessionAuthority else { return }
        let ids = Self.snapshotSessionIDs(object, asked: sessionId)
        noteAuthorityAliases(ids)
        let running = object["running"]?.boolValue
        let snapshotTurn = Self.exactIntValue(object["execution_generation"])
        for id in ids {
            // A snapshot older than a turn this socket already saw start
            // (taken before that turn's message.start, answered after it)
            // says nothing about whether that turn runs.
            let predatesSeenTurn = snapshotTurn.map { $0 < (executionGenerations[id] ?? $0) } ?? false
            noteAuthorityFences(
                sessionId: id,
                generation: Self.exactIntValue(object["execution_generation"]),
                revision: Self.exactIntValue(object["revision"])
            )
            if predatesSeenTurn { continue }
            if running == true { authorityRunningSessions.insert(id) }
            if running == false { authorityRunningSessions.remove(id) }
        }
        noteLostTurn(object["pending"], sessionIds: Array(ids))
        guard let prompts = object["prompts"]?.arrayValue else { return }
        // A resume lists every prompt Hermes still waits on in the chat: one
        // it no longer lists was answered elsewhere or its turn ended.
        // Only a prompt the snapshot could have listed: one a later turn
        // asked while the resume was on its way stays, and so does one the
        // snapshot's own turn asked while it still runs, since its event can
        // land after Hermes took the snapshot and before the reply. A kept
        // prompt Hermes no longer waits on still reads right when answered.
        let listed = Set(prompts.compactMap { $0.objectValue?["prompt_id"]?.stringValue })
        let snapshotGeneration = Self.exactIntValue(object["execution_generation"])
        for (id, prompt) in authorityPrompts where ids.contains(prompt.sessionId) && !listed.contains(id)
            && snapshotGeneration.map({ prompt.generation < $0 || (prompt.generation == $0 && running == false) }) == true {
            authorityPrompts.removeValue(forKey: id)
        }
        for prompt in prompts {
            // A listed prompt is the running turn's when it names none.
            notePrompt(prompt.objectValue, sessionId: object["session_id"]?.stringValue ?? sessionId,
                       askingGeneration: running == true ? snapshotGeneration : nil)
        }
    }

    /// A `session.mutate` on the authority: fenced by the session's
    /// revision, and by its turn generation for what changes the
    /// conversation or its run (branch, compress, a model or folder pick),
    /// which Hermes refuses without one.
    /// A `revision_conflict` or `stale_generation` refusal carries the
    /// current fences, so it goes again once with them, as Hermes' own
    /// clients do.
    private func authorityMutation(
        sessionId: String,
        operation: String,
        payload: [String: Any],
        fencesGeneration: Bool = false,
        profile: String? = nil,
        timeout: TimeInterval = requestTimeout
    ) async throws -> AnyCodable {
        func params() -> [String: Any] {
            var params: [String: Any] = [
                "session_id": sessionId,
                "request_id": UUID().uuidString.lowercased(),
                "operation": operation,
                "payload": payload,
                "expected_revision": sessionRevisions[sessionId] ?? 0
            ]
            if fencesGeneration { params["expected_generation"] = executionGenerations[sessionId] ?? 0 }
            if let profile, !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                params["profile"] = profile
            }
            return params
        }
        let result: AnyCodable
        do {
            result = try await rpc("session.mutate", params: params(), timeout: timeout)
        } catch let error as RpcError where ["revision_conflict", "stale_generation"].contains(error.reason ?? "")
            && (error.revision != nil || error.executionGeneration != nil) {
            if let revision = error.revision { sessionRevisions[sessionId] = revision }
            if let generation = error.executionGeneration { executionGenerations[sessionId] = generation }
            result = try await rpc("session.mutate", params: params(), timeout: timeout)
        }
        if let object = result.objectValue {
            noteAuthorityFences(
                sessionId: sessionId,
                generation: Self.exactIntValue(object["execution_generation"]),
                revision: Self.exactIntValue(object["revision"])
            )
        }
        return result
    }

    /// A control of the running turn (steer, redirect, interrupt) on the
    /// authority, which names the turn by its generation.
    private func authorityControl(
        _ method: String, sessionId: String, text: String? = nil, generation: Int? = nil
    ) -> GatewayRequest {
        var params: [String: Any] = [
            "session_id": sessionId,
            "execution_generation": generation ?? executionGenerations[sessionId] ?? 0
        ]
        if let text { params["text"] = text }
        return GatewayRequest(method: method, params: params)
    }

    // MARK: - API Methods

    /// Matches the React Native transport: the default profile uses no
    /// parameters, while every other profile carries its gateway context even
    /// though `session.list` itself has no explicit arguments.
    func sessions() async throws -> [SessionSummary] {
        let result = try await rpc("session.list", params: nil)
        return MessageNormalizer.normalizeSessions(result, profile: profile)
    }

    // MARK: - Bot Mode

    /// THE Bot Mode capability call. A gateway old enough to lack the method
    /// has no Bot Mode; callers classify the thrown error with
    /// `isMissingRPCMethod`. Rows carry `canonical_session`, `last_session`,
    /// `ui_meta['hermes-bots']`, and `has_avatar`. The listing is
    /// gateway-wide (`list_profiles()`), so it is sent UNSCOPED: the
    /// dashboard profile context must never shrink the roster.
    func botRoster() async throws -> BotRosterSnapshot {
        let result = try await rpc("profiles.list", params: nil, scoped: false)
        guard let snapshot = BotRosterDecoder.decode(result) else {
            throw HermesError.invalidResponse
        }
        return snapshot
    }

    /// The bot's canonical-chat registry lookup: the profile's session titled
    /// exactly "Bot Chat", window-free, hidden rows included — the gateway
    /// answers the indexed exact-title scan with at most one row. Explicit
    /// `profile` routing is the identity contract; `scopeParams` never
    /// overrides a caller-supplied profile.
    func findBotChatSession(profile: String) async throws -> [BotChatLookupRow] {
        let result = try await rpc("session.list", params: [
            "profile": profile,
            "title": BotMode.canonicalChatTitle,
            "limit": BotMode.lookupSessionLimit,
            "include_hidden": true
        ])
        guard let rows = BotChatLookupDecoder.decode(result) else {
            throw HermesError.invalidResponse
        }
        return rows
    }

    /// Creates the bot's ONE forever chat: born hidden, titled "Bot Chat",
    /// and always following the profile's CURRENT model/provider config.
    /// Older dashboards ignore the unknown `hidden`/`follow_profile_config`
    /// params (upstream behavior); the gateway's session authority takes
    /// both (probed, #1631). The stored row is lazy until the eager
    /// `session.title` write lands.
    func createBotChatSession(profile: String) async throws -> (sessionId: String, storedSessionId: String?) {
        let result = try await shapedRPC { authority in
            GatewayRequest(method: "session.create", params: Self.createParams([
                "profile": profile,
                "title": BotMode.canonicalChatTitle,
                "hidden": true,
                "follow_profile_config": true
            ], authority: authority))
        }
        let object = result.objectValue ?? [:]
        if let id = object["session_id"]?.stringValue { noteAuthorityFences(fromSnapshot: object, sessionId: id) }
        let sessionId = object["session_id"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !sessionId.isEmpty else { throw HermesError.invalidResponse }
        let stored = ["stored_session_id", "storedSessionId", "session_key"]
            .compactMap { object[$0]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        noteSessionProfile(profile, for: [sessionId, stored])
        return (sessionId, stored)
    }

    // MARK: - Bot management
    //
    // Every `profiles.*` write addresses its profile through `name` and is
    // sent UNSCOPED, like `profiles.list`: the dashboard's own profile
    // context must never redirect a write meant for another bot.

    /// `profiles.create` with `BotCreateRequest.params`. A cloning create
    /// copies the source's config, so it can take longer than a fresh one.
    @discardableResult
    func createBotProfile(params: [String: Any]) async throws -> AnyCodable {
        try await rpc("profiles.create", params: params, timeout: 60, scoped: false)
    }

    /// `setup.runtime_check` for one profile: whether its sessions can reach
    /// a model. Nil when the gateway lacks the method.
    func botRuntimeCheck(profile: String) async -> AnyCodable? {
        try? await rpc("setup.runtime_check", params: ["profile": profile], timeout: 30, scoped: false)
    }

    /// `image.generate` probe: whether Hermes has an image backend set up.
    /// Nil when it didn't say (an older gateway without the method).
    func imageGenerationAvailable() async -> Bool? {
        let result = try? await rpc(
            "image.generate",
            params: PictureGeneration.probeParams,
            timeout: PictureGeneration.probeTimeoutSeconds,
            scoped: false
        )
        return PictureGeneration.isAvailable(probe: result)
    }

    /// `image.generate`: one square picture from `prompt`.
    func generateImage(prompt: String) async throws -> AnyCodable {
        try await rpc(
            "image.generate",
            params: PictureGeneration.params(prompt: prompt),
            timeout: PictureGeneration.timeoutSeconds,
            scoped: false
        )
    }

    /// `mcp.catalog` for a profile: Hermes' bundled MCP servers, with the
    /// keys each needs. Like the `profiles.*` writes, the bot is named in
    /// `profile`, never taken from the dashboard's own scope.
    func botMcpCatalog(profile: String) async throws -> [BotMcpCatalogEntry] {
        let result = try await rpc("mcp.catalog", params: ["profile": profile], scoped: false)
        return BotMcpSetup.catalog(from: result)
    }

    /// `mcp.servers.list` for a profile: its servers' auth, secrets redacted.
    func botMcpServers(profile: String) async throws -> [BotMcpServerSummary] {
        let result = try await rpc("mcp.servers.list", params: ["profile": profile], scoped: false)
        return BotMcpSetup.servers(from: result)
    }

    // MARK: - Bot Screen (display.*)

    /// One of Hermes' `display.*` methods for a bot's screen, scoped to its
    /// profile (every handler answers for the profile it's given; without
    /// one, the dashboard's own).
    func display(_ method: String, profile: String, params: [String: Any] = [:],
                 timeout: TimeInterval = requestTimeout) async throws -> [String: AnyCodable] {
        var params = params
        params["profile"] = profile
        let result = try await rpc(method, params: params, timeout: timeout, scoped: false)
        return result.objectValue ?? [:]
    }

    /// The upgrade for a screen's RFB stream (`/api/display/ws`), with the
    /// connection's own headers, as the chat socket's: the single-use ticket
    /// `display.observe` minted on this socket is what admits it.
    func displayStreamRequest(path: String, ticket: String) async throws -> URLRequest {
        let url: URL
        do {
            url = try ConnectionURLPolicy.webSocketURL(
                baseURL: connection.baseUrl,
                path: path.hasPrefix("/") ? path : "/" + path,
                queryItems: [URLQueryItem(name: "display_ticket", value: ticket)]
            )
        } catch {
            throw HermesError.invalidUrl
        }
        var request = URLRequest(url: url)
        request = request.applyingProxyHeaders(cloudflare: cloudflareAccess)
        request.setValue("conduit", forHTTPHeaderField: "X-Conduit-Client")
        // Which Conduit: the plugin notes the apps that reach a host (OtherAppOffer).
        request.setValue(OtherAppOffer.platform, forHTTPHeaderField: OtherAppOffer.platformHeader)
        guard let requestAuthorizer else { return request }
        return try await requestAuthorizer.authorizeUpgrade(request)
    }

    /// Answers the Bot Screen install's sudo request; an empty password
    /// cancels it.
    func respondToDisplaySudo(requestId: String, password: String) async throws {
        try await sendServerRequestResult(id: requestId, result: ["value": password])
        openServerRequestIDs.remove(requestId)
        pendingDisplaySudo.removeValue(forKey: requestId)
    }

    /// `mcp.servers.add` from a catalog preset.
    func addBotMcpServer(profile: String, name: String, preset: String) async throws -> AnyCodable {
        try await ProfileConfigWriteQueue.runThrowing { [self] in
            try await rpc(
                "mcp.servers.add",
                params: ["profile": profile, "name": name, "preset": preset],
                timeout: 60,
                scoped: false
            )
        }
    }

    /// `mcp.servers.add` from an entry typed in Conduit, not the catalog
    /// (Add Server on the Connectors tab and Edit Bot's MCP page). Hermes
    /// checks the entry, refuses a name already taken, and keeps a bearer
    /// token in the profile's .env, writing only a reference to it into
    /// the config.
    func addMcpServer(profile: String, name: String, config: [String: Any], bearerToken: String?) async throws -> AnyCodable {
        var params: [String: Any] = ["profile": profile, "name": name, "config": config]
        if let bearerToken { params["bearer_token"] = bearerToken }
        return try await ProfileConfigWriteQueue.runThrowing { [self] in
            try await rpc("mcp.servers.add", params: params, timeout: 60, scoped: false)
        }
    }

    /// `mcp.servers.set_api_key`: Hermes keeps the value in the profile's
    /// .env; the config only references it.
    func setBotMcpKey(profile: String, name: String, envVar: String, value: String) async throws {
        _ = try await rpc(
            "mcp.servers.set_api_key",
            params: ["profile": profile, "name": name, "env_var": envVar, "value": value],
            scoped: false
        )
    }

    /// `mcp.servers.test`: connect, list tools, disconnect. A cold `npx`
    /// server can take a while.
    func testBotMcpServer(profile: String, name: String) async throws -> AnyCodable {
        try await rpc("mcp.servers.test", params: ["profile": profile, "name": name], timeout: 120, scoped: false)
    }

    /// `mcp.servers.oauth.<action>` (start, poll, callback, cancel).
    func botMcpOAuth(_ action: String, params: [String: Any]) async throws -> AnyCodable {
        try await rpc("mcp.servers.oauth.\(action)", params: params, timeout: 60, scoped: false)
    }

    /// `profiles.describe`: the editor snapshot (description, SOUL.md, the
    /// profile's own model pin, and its skills, toolsets and MCP servers).
    func describeBotProfile(name: String) async throws -> BotProfileDetails {
        let result = try await rpc("profiles.describe", params: ["name": name], scoped: false)
        guard let object = result.objectValue else { throw HermesError.invalidResponse }
        let model = object["model"]?.objectValue ?? [:]
        return BotProfileDetails(
            description: object["description"]?.stringValue ?? "",
            soul: object["soul"]?.stringValue ?? "",
            provider: model["provider"]?.stringValue ?? "",
            model: model["default"]?.stringValue ?? "",
            capabilities: BotCapabilities(describe: object)
        )
    }

    /// `profiles.configure` model pin. `confirmed` resends a pick the
    /// gateway first answered with `confirm_required`.
    func configureBotModel(name: String, provider: String, model: String, confirmed: Bool) async throws -> AnyCodable {
        var params: [String: Any] = ["name": name, "provider": provider, "model": model]
        if confirmed { params["confirm_expensive_model"] = true }
        // A profile config write: it waits its turn with Settings' saves.
        return try await ProfileConfigWriteQueue.runThrowing { [self] in
            try await rpc("profiles.configure", params: params, scoped: false)
        }
    }

    /// `profiles.configure`. Sections are independent; the answer's
    /// `applied` reports each. `expectedMetaRevision` turns the ui_meta
    /// write into a compare-and-swap against the roster snapshot it was
    /// built from. `sections` carries `BotCapabilities.configureParams`.
    func configureBotProfile(
        name: String,
        botMeta: [String: Any]? = nil,
        expectedMetaRevision: Int? = nil,
        description: String? = nil,
        soul: String? = nil,
        sections: [String: Any] = [:]
    ) async throws -> AnyCodable {
        var params: [String: Any] = sections.merging(["name": name]) { _, new in new }
        if let botMeta {
            params["ui_meta"] = [BotManagement.uiMetaKey: botMeta]
            if let expectedMetaRevision {
                params["ui_meta_expected_revisions"] = [BotManagement.uiMetaKey: expectedMetaRevision]
            }
        }
        if let description { params["description"] = description }
        if let soul { params["soul"] = soul }
        return try await ProfileConfigWriteQueue.runThrowing { [self] in
            try await rpc("profiles.configure", params: params, scoped: false)
        }
    }

    /// Hermes Desktop's group projection as the gateway holds it now: the
    /// `default` profile's `ui_meta['hermes-bots-groups']` and that key's
    /// compare-and-swap revision (nil on a gateway without revisions).
    func desktopGroupProjection() async throws -> (snapshot: AnyCodable?, revision: Int?) {
        let result = try await rpc("profiles.list", params: nil, scoped: false)
        guard let rows = result.objectValue?["profiles"]?.arrayValue else { throw HermesError.invalidResponse }
        let row = rows.first {
            $0.objectValue?["name"]?.stringValue == DesktopGroupChatDecoder.profileName
        }?.objectValue
        let key = DesktopGroupChatDecoder.metaKey
        // A revision that isn't a whole number reads as none: no CAS
        // rather than a wrong one.
        let revision = row?["ui_meta_revisions"]?.objectValue.flatMap { revisions in
            revisions[key] == nil ? 0 : HermesClient.exactIntValue(revisions[key])
        }
        return (row?["ui_meta"]?.objectValue?[key], revision)
    }

    /// Writes Hermes Desktop's group projection back whole
    /// (`profiles.configure` on the `default` profile), compare-and-swap
    /// against `expectedRevision` when the gateway gave one.
    func writeDesktopGroupProjection(_ envelope: [String: Any], expectedRevision: Int?) async throws -> AnyCodable {
        let key = DesktopGroupChatDecoder.metaKey
        var params: [String: Any] = [
            "name": DesktopGroupChatDecoder.profileName,
            "ui_meta": [key: envelope],
        ]
        if let expectedRevision { params["ui_meta_expected_revisions"] = [key: expectedRevision] }
        return try await ProfileConfigWriteQueue.runThrowing { [self] in
            try await rpc("profiles.configure", params: params, scoped: false)
        }
    }

    /// `profiles.get_asset` for the bot's avatar. Nil when it has none.
    func botAvatar(name: String) async throws -> Data? {
        let result = try await rpc("profiles.get_asset", params: [
            "name": name,
            "asset": BotManagement.avatarAsset
        ], scoped: false)
        return BotAvatarImage.imageData(fromGetAssetResult: result)
    }

    /// `profiles.set_asset`: stores the avatar PNG, or clears it when nil.
    func setBotAvatar(name: String, png: Data?) async throws {
        var params: [String: Any] = ["name": name, "asset": BotManagement.avatarAsset]
        if let png {
            params["data"] = BotAvatarImage.dataURL(png: png)
        } else {
            params["clear"] = true
        }
        _ = try await rpc("profiles.set_asset", params: params, scoped: false)
    }


    /// Projects are a newer, optional gateway capability. Unlike the ordinary
    /// session catalog, membership comes from Hermes' server-side project tree
    /// so every Hermes client sees the same organization.
    /// `inProfile` reads another profile's projects, which Hermes keeps in
    /// that profile's own projects.db (a project page that gathers every
    /// profile's chats in one folder, issue 1761).
    func projects(inProfile explicit: String? = nil) async throws -> [ProjectSummary] {
        var params: [String: Any] = ["preview_limit": 3]
        if let explicit { params["profile"] = explicit }
        let result = try await rpc("projects.tree", params: params)
        return MessageNormalizer.normalizeProjects(result, profile: explicit ?? profile)
    }

    func projectSessions(_ projectId: String, inProfile explicit: String? = nil) async throws -> ProjectSessionDetail? {
        var params: [String: Any] = ["project_id": projectId]
        if let explicit { params["profile"] = explicit }
        let result = try await rpc("projects.project_sessions", params: params)
        return MessageNormalizer.normalizeProjectSessions(result, profile: explicit ?? profile)
    }

    func createProject(name: String, folders: [String]) async throws -> ProjectSummary? {
        let result = try await rpc("projects.create", params: [
            "name": name,
            "folders": folders,
            "primary_path": folders.first ?? "",
            "use": true
        ])
        guard let project = result.objectValue?["project"] else { return nil }
        return MessageNormalizer.normalizeProject(project, profile: profile)
    }

    func renameProject(_ projectId: String, name: String) async throws {
        _ = try await rpc("projects.update", params: ["id": projectId, "name": name])
    }

    /// Removes the project record and its folder list from projects.db. The
    /// folders, files and conversations themselves are left untouched.
    func deleteProject(_ projectId: String) async throws {
        _ = try await rpc("projects.delete", params: ["id": projectId])
    }

    /// Re-homes a stored session's workspace into `cwd`, the same RPC Hermes
    /// Desktop's "Move to project" uses. Project membership follows the
    /// session's folder, so moving the folder is moving the session; the
    /// gateway also re-anchors a live agent bound to the row. Returns the
    /// folder the gateway actually stored.
    @discardableResult
    func moveSessionWorkspace(_ sessionKey: String, cwd: String) async throws -> String {
        var result: AnyCodable?
        // The authority has no `session.workspace.move`: the move is a
        // `workspace` mutation of the session's folder.
        if !speaksSessionAuthority {
            do {
                // A Bot Chat opened under another profile moves in that one,
                // as the authority's mutation does (`scopeParams` goes by
                // `session_id`, which this verb doesn't send).
                var params: [String: Any] = ["session_key": sessionKey, "cwd": cwd]
                if let owner = sessionProfiles[sessionKey] { params["profile"] = owner }
                result = try await rpc("session.workspace.move", params: params)
            } catch let error as RpcError where speaksSessionAuthority && error.refusesShape {}
        }
        if result == nil {
            result = try await authorityMutation(
                sessionId: sessionKey, operation: "workspace", payload: ["cwd": cwd], fencesGeneration: true
            )
        }
        let moved = result?.objectValue?["cwd"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return moved.isEmpty ? cwd : moved
    }

    /// How long the gateway has sent nothing on this socket.
    var quietInterval: TimeInterval { Date().timeIntervalSince(lastInboundAt) }

    /// One ping for a socket that may have died unseen while iOS held
    /// Conduit suspended (#1362): one that doesn't answer is closed, as the
    /// keepalive closes one, so the ordinary reconnect takes over. It waits
    /// as long as a keepalive ping, since off screen a relayed path can be
    /// slow without being dead. True when it answered, or anything else came
    /// from the gateway meanwhile; skipped, as `healthCheck` is, while a
    /// large frame is still being written.
    func checkLiveness() async -> Bool {
        guard let socket, isConnected else { return false }
        guard requestsBeingWritten.isEmpty else { return true }
        let started = Date()
        do {
            try await ping(timeout: keepalivePingTimeout)
            return true
        } catch {
            // A cancelled check says nothing about the socket.
            if error is CancellationError || Task.isCancelled { return true }
            guard self.socket === socket, !closedIntentionally else { return false }
            if lastInboundAt > started { return true }
            logger.error("Liveness ping unanswered; closing the socket")
            ownCloseCause = "liveness ping unanswered"
            socket.cancel(with: .goingAway, reason: nil)
            return false
        }
    }

    /// Is this socket still alive? Asked when Conduit comes back to the
    /// foreground with a socket iOS may have killed while it slept (#417).
    ///
    /// `gateway.ping` is the heartbeat Hermes answers on the socket's read
    /// loop itself, ahead of the requests waiting their turn (upstream
    /// `tui_gateway/ws.py`). Hermes runs a socket's other requests one at a
    /// time, so the old `ping` waited behind a slow one (`approval.pending`
    /// for a whole agent build after a restart, issue 4263), timed out, and
    /// a working socket was closed. It measures the socket, never how long
    /// a request takes, so it gets a shorter budget than the `session.list`
    /// it replaced: the 5 s Hermes Desktop gives the same probe. Unscoped,
    /// because it takes no arguments at all.
    ///
    /// Any answer travelled over this socket, so it proves the socket alive
    /// exactly as a pong would: a gateway that predates `gateway.ping`
    /// answering "method not found", or any other refusal.
    ///
    /// While a request's frame is still being written (a picture going up),
    /// the ping would wait behind it past its budget and drop a working
    /// socket: that request's own budget answers for the socket instead
    /// (#1265).
    func healthCheck() async throws {
        guard requestsBeingWritten.isEmpty else {
            logger.notice("Connection check skipped: a large frame is still being written")
            return
        }
        try await ping(timeout: Self.pingTimeout)
    }

    private func ping(timeout: TimeInterval) async throws {
        do {
            _ = try await rpc(Self.pingMethod, params: nil, timeout: timeout, scoped: false)
        } catch is RpcError {
            // Refused, but answered over this socket.
            return
        }
    }

    /// The liveness probe's method (see `healthCheck`).
    nonisolated static let pingMethod = "gateway.ping"

    /// Resumes a session with the compact projection: `omit_messages` asks
    /// the gateway to suppress the persisted transcript copy in the response
    /// (`messages: []`) because the caller hydrates it through the
    /// authenticated REST history route, exactly like Hermes Desktop. Older
    /// gateways read `session.resume` params loosely and simply ignore the
    /// unknown flag, degrading to the historical full response. AppState owns
    /// the REST hydration and falls back to `openSessionLegacy` when no
    /// usable history source exists.
    func openSession(_ sessionId: String, profile: String? = nil) async throws -> SessionResumeResult {
        try await resumeSession(sessionId, omitMessages: true, profile: profile)
    }

    /// Resume variant that carries the persisted transcript inside the RPC
    /// response. Used when compact resume cannot be hydrated (missing bridge,
    /// a gateway without the history endpoint, or history rows that resolved
    /// to a foreign session). Its response is the largest ordinary payload in
    /// the app, so it uses the dedicated `legacyResumeTimeout`.
    func openSessionLegacy(_ sessionId: String, profile: String? = nil) async throws -> SessionResumeResult {
        try await resumeSession(sessionId, omitMessages: false, profile: profile)
    }

    /// Compact responses are tiny, so they ride the ordinary request budget;
    /// the legacy transcript response gets the generous bounded budget.
    static func resumeTimeout(omitMessages: Bool) -> TimeInterval {
        omitMessages ? requestTimeout : legacyResumeTimeout
    }

    private func resumeSession(
        _ sessionId: String,
        omitMessages: Bool,
        profile: String? = nil
    ) async throws -> SessionResumeResult {
        let heldBefore = openServerRequestIDs
        let object = try await resumeSessionObject(sessionId, omitMessages: omitMessages, profile: profile)
        var result = resumeResult(from: object, sessionId: sessionId)
        // Known only from the socket that asked: one handed on meanwhile
        // takes its requests along.
        if hasReadGatewayReady, !speaksSessionAuthority, socketHolder === self, object["prompts"] == nil {
            // One asked while the resume was on its way is newer than it.
            result.standaloneOpenRequestIDs = openServerRequestIDs.subtracting(heldBefore)
                .union(Self.openRequestIDs(in: object["open_requests"]))
        }
        return result
    }

    /// Hermes' live reconnect (what Hermes Desktop's `client.hello` does):
    /// a socket that says which of a chat's events it already has, with
    /// `session.events.since`, before it resumes that chat is taken for the
    /// same viewer coming back. Its resume then skips re-reading the chat's
    /// settings from the profile and reuses the tool inventory for five
    /// minutes, where a plain resume after 30 s away rebuilt both: on
    /// Eric's host that was most of a 0.5 to 3.4 s resume (resume_trace,
    /// 2026-12-16).
    ///
    /// It costs no round trip: the frame goes out just ahead of the
    /// resume's, and Hermes answers a socket's session requests one at a
    /// time in the order they came (`tui_gateway/ws.py`'s serial lane), so
    /// the replay is in place when the resume reads it. Its answer is never
    /// waited for and lands as an unmatched reply: the replayed events are
    /// left alone, as a plain reconnect leaves them, since the chat's rows
    /// are read again anyway, and Hermes sends whatever lands between the
    /// two with the resume. A refusal (an older gateway, a gateway restart's
    /// new epoch, a ring that dropped what came after the cursor) leaves the
    /// resume a plain open, as before.
    ///
    /// Only on the session authority, for a chat this socket hasn't resumed
    /// yet, with a cursor an earlier socket kept.
    private func sendReconnectReplay(for sessionId: String, profile: String?) {
        guard speaksSessionAuthority, !resumedOnThisSocket.contains(sessionId),
              let cursor = ReplayCursors.shared.cursor(dashboard: connection.baseUrl, session: sessionId),
              let socket, socket.closeCode == .invalid, isConnected else { return }
        // The resume's own profile wins, as it does for the resume.
        var replay: [String: Any] = [
            "session_id": sessionId,
            "last_seen": cursor.sequence,
            "replay_epoch": cursor.epoch
        ]
        if let profile { replay["profile"] = profile }
        let params = scopeParams(replay)?.mapValues { AnyCodable.from($0) }
        let request = JsonRpcRequest(id: incrementRequestId(), method: "session.events.since", params: params)
        guard let body = try? JSONEncoder().encode(request) else { return }
        logger.notice("Sending the reconnect replay ahead of a resume")
        socket.send(.string(String(decoding: body, as: UTF8.self))) { [logger] error in
            if let error { logger.notice("The reconnect replay wasn't sent: \(LogRedaction.message(error), privacy: .public)") }
        }
    }

    /// The resume's replay cursor (`replay_epoch`, `last_sequence`), under
    /// every id it answered for, and the chat counted as held by this socket.
    private func noteReplayCursor(fromSnapshot object: [String: AnyCodable], sessionId: String) {
        let ids = Self.snapshotSessionIDs(object, asked: sessionId)
        resumedOnThisSocket.formUnion(ids)
        guard speaksSessionAuthority, let epoch = object["replay_epoch"]?.stringValue, !epoch.isEmpty,
              let sequence = Self.exactIntValue(object["last_sequence"]), sequence >= 0 else { return }
        ReplayCursors.shared.note(ReplayCursor(epoch: epoch, sequence: sequence),
                                  dashboard: connection.baseUrl, sessions: ids)
    }

    /// An event's `seq` moves its chat's cursor on, within the epoch its
    /// resume named (events don't carry one).
    private func noteReplaySequence(fromEvent event: [String: AnyCodable]?) {
        guard speaksSessionAuthority, let event, let sessionId = event["session_id"]?.stringValue,
              !sessionId.isEmpty, let sequence = Self.exactIntValue(event["seq"]) else { return }
        ReplayCursors.shared.advance(to: sequence, dashboard: connection.baseUrl, session: sessionId)
    }

    /// The ids a snapshot answered for: the one asked, its runtime id and
    /// its stored id, under any of the names a resume gives it.
    static func snapshotSessionIDs(_ object: [String: AnyCodable], asked sessionId: String) -> Set<String> {
        Set([sessionId, object["session_id"]?.stringValue, object["stored_session_id"]?.stringValue,
             object["storedSessionId"]?.stringValue, object["session_key"]?.stringValue]
            .compactMap { $0 }.filter { !$0.isEmpty })
    }

    /// The `session.resume` response, with its open requests taken in.
    private func resumeSessionObject(
        _ sessionId: String,
        omitMessages: Bool,
        profile: String? = nil
    ) async throws -> [String: AnyCodable] {
        var params: [String: Any] = [
            "session_id": sessionId,
            "cols": 96,
            "source": "desktop"
        ]
        if omitMessages {
            params["omit_messages"] = true
        }
        // A bot chat lives in the bot profile's state.db; the gateway's
        // `session.resume` reads the `profile` param to open that store
        // (`_profile_home(params.profile)`). Without it the resume lands on
        // the dashboard profile and cannot see the session.
        if let profile, !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            params["profile"] = profile
        }
        sendReconnectReplay(for: sessionId, profile: params["profile"] as? String)
        let result = try await shapedRPC(timeout: Self.resumeTimeout(omitMessages: omitMessages)) { authority in
            var shaped = params
            if !omitMessages && !authority {
                // The transcript without the copy of every picture stored
                // in it (#652); a gateway without the flag ignores it, and
                // the authority refuses it.
                shaped["inline_images"] = false
            }
            return GatewayRequest(method: "session.resume", params: shaped)
        }
        let object = result.objectValue ?? [:]
        noteAuthorityFences(fromSnapshot: object, sessionId: sessionId)
        // A resume carried over a hand-off is answered after the socket
        // went on: the client holding it now reads the chat's events.
        let holder = socketHolder
        if holder !== self { holder.noteAuthorityFences(fromSnapshot: object, sessionId: sessionId) }
        noteReplayCursor(fromSnapshot: object, sessionId: sessionId)
        // The profile the resume went to: the one named, else the one
        // `scopeParams` named for this chat. Only a named profile changes it.
        let named = profile?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? profile : nil
        noteSessionProfile(named ?? sessionProfiles[sessionId], for: [
            sessionId, object["session_id"]?.stringValue,
            object["stored_session_id"]?.stringValue, object["storedSessionId"]?.stringValue,
            object["session_key"]?.stringValue
        ])
        if speaksSessionAuthority {
            // The authority's open questions come back in `prompts`, in the
            // live event's shape: shown again like the live event. Its
            // approvals ride the resume result (`promptApprovalPayloads`),
            // drawn when the resume lands.
            let promptSession = object["session_id"]?.stringValue ?? sessionId
            for prompt in object["prompts"]?.arrayValue ?? [] {
                guard let payload = prompt.objectValue, payload["kind"]?.stringValue == "clarify",
                      let clarify = MessageNormalizer.clarifyActivity(from: payload) else { continue }
                onEvent?(.clarify(sessionId: promptSession, activity: clarify))
            }
        }
        for id in Self.openRequestIDs(in: object["open_requests"]) {
            openServerRequestIDs.insert(id)
        }
        // A Bot Screen install still waiting on its sudo password asks again
        // on the new connection, as the live frame does.
        for entry in object["open_requests"]?.arrayValue ?? [] {
            guard let request = entry.objectValue,
                  request["method"]?.stringValue == Self.displayInstallSudo,
                  let id = request["id"]?.stringValue, !id.isEmpty,
                  pendingDisplaySudo[id] == nil else { continue }
            let profileKey = request["params"]?.objectValue?["profile_key"]?.stringValue ?? ""
            pendingDisplaySudo[id] = profileKey
            NotificationCenter.default.post(name: .hermesDisplaySudo, object: self, userInfo: [
                "request_id": id, "profile_key": profileKey
            ])
        }
        // Anything replayed that this client cannot present is declined
        // exactly like the live frame, or it would stall the agent until its
        // deadline after every reconnect.
        for entry in object["open_requests"]?.arrayValue ?? [] {
            guard let request = entry.objectValue,
                  let method = request["method"]?.stringValue,
                  !Self.handlesServerRequest(method),
                  let id = request["id"]?.stringValue, !id.isEmpty else { continue }
            declineServerRequest(id: .string(id), method: method)
        }
        // An input request no card can show (no session, or a login with
        // no origin) is refused as the live frame is, not left to wait.
        var refusedInputIDs: Set<String> = []
        for entry in object["open_requests"]?.arrayValue ?? [] {
            guard let request = entry.objectValue,
                  let method = request["method"]?.stringValue,
                  InputPromptActivity.Kind(rawValue: method) != nil,
                  let id = request["id"]?.stringValue, !id.isEmpty,
                  InputPromptActivity.from(
                      requestId: id, method: method, params: request["params"]?.objectValue ?? [:]
                  ) == nil else { continue }
            openServerRequestIDs.remove(id)
            refusedInputIDs.insert(id)
            writeServerRequestReply(id: .string(id), error: (Self.invalidParamsCode, "\(method) request without the fields its card needs"))
        }
        for entry in object["open_requests"]?.arrayValue ?? [] {
            guard let request = entry.objectValue,
                  request["method"]?.stringValue == "approval",
                  let id = request["id"]?.stringValue,
                  let params = request["params"]?.objectValue,
                  let queueID = params["request_id"]?.stringValue,
                  !queueID.isEmpty else { continue }
            approvalQueueIDs[id] = (queueID, params["session_id"]?.stringValue ?? "")
        }
        for entry in object["open_requests"]?.arrayValue ?? [] {
            guard let request = entry.objectValue,
                  let method = request["method"]?.stringValue,
                  method == "clarify" || InputPromptActivity.Kind(rawValue: method) != nil,
                  let id = request["id"]?.stringValue, !refusedInputIDs.contains(id),
                  let session = request["params"]?.objectValue?["session_id"]?.stringValue else { continue }
            clarifySessions[id] = session
        }
        return object
    }

    /// A resume's `running` and `status`. Hermes leaves both out when it
    /// reattaches a live chat that has no stored row yet (`info.lazy`): an
    /// empty new chat whose socket dropped while Conduit was away. Nothing
    /// was ever sent in it (its first message writes the row), so it is
    /// idle, not an old gateway that can't say (an App Store review,
    /// 2026-11-02, and Eric's, 2026-11-04).
    nonisolated static func resumeLiveness(_ object: [String: AnyCodable]) -> [String: AnyCodable] {
        var liveness: [String: AnyCodable] = [:]
        for key in ["running", "status"] {
            if let value = object[key] { liveness[key] = value }
        }
        let info = object["info"]?.objectValue
        // Only when nothing else says: `running` in `info`, or a status
        // other than idle, still speaks for itself. A JSON null says nothing.
        let status = object["status"]?.stringValue ?? info?["status"]?.stringValue
        if object["running"]?.boolValue == nil, info?["running"]?.boolValue == nil,
           info?["lazy"]?.boolValue == true, status == nil || status == "idle" {
            liveness["running"] = .bool(false)
            if object["status"]?.stringValue == nil { liveness["status"] = .string("idle") }
        }
        return liveness
    }

    /// The fields a resume's runtime snapshot reads: `info`, with the
    /// resume's own liveness fields over it.
    nonisolated static func resumeSnapshotFields(_ object: [String: AnyCodable]) -> [String: AnyCodable] {
        var fields = object["info"]?.objectValue ?? [:]
        fields.merge(resumeLiveness(object)) { _, top in top }
        return fields
    }

    private func resumeResult(from object: [String: AnyCodable], sessionId: String) -> SessionResumeResult {
        let resolvedId = object["session_id"]?.stringValue ?? sessionId
        // The durable stored key is parsed separately from the runtime id and
        // stays nil when the gateway omits it (legacy gateways). Callers must
        // not treat the runtime `session_id` as durable identity evidence.
        let storedId = ["stored_session_id", "storedSessionId", "session_key"]
            .compactMap { object[$0]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let messages = MessageNormalizer.normalizeMessages(
            object["messages"]?.arrayValue ?? []
        )
        var snapshotObject = Self.resumeSnapshotFields(object)
        // Pending decisions and the plan ride the resume response top level.
        // Hoist them so the snapshot parser sees the same contract as
        // session.info.
        for key in ["pending_clarify", "pending_approval", "pending_connection", "todo_state", "pending", "prompts"] {
            if let value = object[key] {
                snapshotObject[key] = value
            }
        }
        // Current Hermes no longer sends `pending_clarify`: an unanswered
        // clarify is a server→client request, re-announced in
        // `open_requests` under its original id. Feed it through the same
        // authoritative restore path (locked batch answers ride `answers`).
        let openClarifies = Self.openClarifyPayloads(in: object["open_requests"])
        // The oldest rides `pending_clarify` only when the resume did not
        // already carry one; every other open clarify rides `open_clarifies`.
        if snapshotObject["pending_clarify"] == nil, let oldest = openClarifies.first {
            snapshotObject["pending_clarify"] = .object(oldest)
            if openClarifies.count > 1 {
                snapshotObject["open_clarifies"] = .array(openClarifies.dropFirst().map { .object($0) })
            }
        } else if !openClarifies.isEmpty {
            snapshotObject["open_clarifies"] = .array(openClarifies.map { .object($0) })
        }
        if let openRequests = object["open_requests"] {
            snapshotObject["open_requests"] = openRequests
        }
        return SessionResumeResult(
            sessionId: resolvedId,
            storedSessionId: storedId,
            messages: messages,
            snapshot: SessionRuntimeSnapshot(
                object: snapshotObject,
                inflight: object["inflight"],
                queued: object["queued"]
            )
        )
    }

    /// The session authority leaves the busy mode to each client (Conduit
    /// steers, redirects or queues by itself) and answers it per chat only
    /// as the chat started. Conduit keeps it in the profile's
    /// `display.busy_input_mode` (AppState+ProfileConfig.swift), which
    /// Conduit for desktop reads too.
    struct BusyInputModeKeptOnPhone: Error {}

    func busyInputMode() async throws -> BusyInputMode {
        guard !speaksSessionAuthority else { throw BusyInputModeKeptOnPhone() }
        let result: AnyCodable
        do {
            result = try await rpc("config.set", params: ["key": "busy", "value": "status"])
        } catch is RpcError where speaksSessionAuthority {
            throw BusyInputModeKeptOnPhone()
        }
        let value = result.objectValue?["value"]?.stringValue?.lowercased()
        return BusyInputMode.fromGatewayValue(value)
    }

    func setBusyInputMode(_ mode: BusyInputMode) async throws {
        guard !speaksSessionAuthority else { return }
        // Saved in the profile config, so it queues with the other saves.
        do {
            _ = try await ProfileConfigWriteQueue.runThrowing { [self] in
                try await rpc("config.set", params: ["key": "busy", "value": mode.rawValue])
            }
        } catch is RpcError where speaksSessionAuthority {}
    }

    /// `session.create`'s params for the server this socket reached. The
    /// dashboard takes Desktop's window shape (`cols`, `source: desktop`);
    /// the authority takes its own create fields only: `gui` is Desktop's
    /// surface there, the effort is `reasoning` and Fast is the `fast`
    /// service tier. `profile` routes on both.
    /// `requestID` is the create's own identity, for the session authority:
    /// the same create sent again (its connection dropped before the
    /// answer) lands on the chat the first one made, never a second one.
    /// The dashboard's closed create contract has no `request_id` (upstream
    /// `SessionCreateParams`), so only the authority's shape carries it;
    /// `createSession` waits for `gateway.ready` before building an identified
    /// create so an early New Chat is not built in the dashboard's shape.
    nonisolated static func createParams(_ params: [String: Any], authority: Bool, requestID: String? = nil) -> [String: Any] {
        guard authority else {
            return params.merging(["cols": 96, "source": "desktop"]) { mine, _ in mine }
        }
        var shaped = params
        shaped["source"] = "gui"
        if let requestID { shaped["request_id"] = requestID }
        if let effort = shaped.removeValue(forKey: "reasoning_effort") { shaped["reasoning"] = effort }
        if let fast = shaped.removeValue(forKey: "fast") as? Bool, fast { shaped["service_tier"] = "fast" }
        return shaped
    }

    /// `inProfile` creates the session in another profile on the same
    /// gateway (a voice job addressed to a bot); nil uses the client's own.
    /// `reportsInfo` gets the settings the chat was created with, when
    /// Hermes' answer carries them (`info`).
    func createSession(model: String? = nil, provider: String? = nil, reasoningEffort: String? = nil, fast: Bool? = nil, cwd: String? = nil, inProfile: String? = nil, requestID: String? = nil,
                       stillCurrent: @MainActor () -> Bool = { true },
                       reportsInfo: @MainActor (SessionRuntimeSnapshot) -> Void = { _ in }) async throws -> (sessionId: String, storedSessionId: String?, profile: String?) {
        // A create that names its request_id is only deduplicated by the
        // session authority, and an early dashboard-shaped create is now
        // taken by the authority without learning the id (#5019). The
        // socket's gateway.ready comes first and names the server, so wait
        // for it before building the frame.
        if requestID != nil, !hasReadGatewayReady {
            guard let original = socket else { throw HermesError.notConnected }
            try await waitForGatewayReady().get()
            try Task.checkCancellation()
            guard socket === original, hasReadGatewayReady else { throw HermesError.connectionClosed }
            // Navigation can supersede an approved retry during this wait.
            guard stillCurrent() else { throw CancellationError() }
        }
        var params: [String: Any] = [:]
        // Keep this explicit instead of relying solely on the generic RPC
        // scope. Hermes Desktop does the same: a global gateway can otherwise
        // create an unscoped session in its launch/default profile.
        if let profile = inProfile ?? profile, !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            params["profile"] = profile
        }
        if let model {
            params["model"] = model
            if let provider { params["provider"] = provider }
        }
        if let reasoningEffort { params["reasoning_effort"] = reasoningEffort }
        if let fast, fast { params["fast"] = true }
        if let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            params["cwd"] = cwd
            // Provenance for Hermes (#52589): a deliberate project/workspace
            // pick must beat a named profile's configured `terminal.cwd` and
            // persist on remote/container backends (issue 3910).
            if !gatewayRefusesCwdExplicit { params["cwd_explicit"] = true }
        }
        let result: AnyCodable
        do {
            result = try await shapedRPC { authority in
                GatewayRequest(method: "session.create", params: Self.createParams(params, authority: authority, requestID: requestID))
            }
        } catch let error as RpcError where params["cwd_explicit"] != nil && error.refusesUnknownParam("cwd_explicit") {
            // A Hermes from before `cwd_explicit` refuses the unknown key
            // before running anything (and always honored client `cwd`): resend
            // once without it and leave it out on later creates on this socket.
            gatewayRefusesCwdExplicit = true
            let via = socketHolder
            via.gatewayRefusesCwdExplicit = true
            params.removeValue(forKey: "cwd_explicit")
            result = try await via.shapedRPC { authority in
                GatewayRequest(method: "session.create", params: Self.createParams(params, authority: authority, requestID: requestID))
            }
        }
        let object = result.objectValue ?? [:]
        let sid = object["session_id"]?.stringValue ?? ""
        noteAuthorityFences(fromSnapshot: object, sessionId: sid)
        let stored = object["stored_session_id"]?.stringValue
        let profile = object["profile"]?.stringValue ?? object["profile_id"]?.stringValue
        if let inProfile { noteSessionProfile(inProfile, for: [sid, stored]) }
        if let info = object["info"]?.objectValue { reportsInfo(SessionRuntimeSnapshot(object: info)) }
        return (sid, stored, profile)
    }

    /// Creates a historical fork rather than a blank conversation. Hermes
    /// preserves the supplied prefix, then lets the new session continue from
    /// the selected assistant response.
    func branchSession(
        parentSessionId: String,
        messages: [SessionBranchMessage],
        title: String,
        cwd: String?
    ) async throws -> (sessionId: String, storedSessionId: String?, profile: String?) {
        if speaksSessionAuthority {
            return try await authorityBranch(parentSessionId: parentSessionId, messages: messages, title: title)
        }
        var params: [String: Any] = [
            "cols": 96,
            "source": "desktop",
            "parent_session_id": parentSessionId,
            "title": title,
            "messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] }
        ]
        // The branch is made in its parent's profile: a Bot Chat's is the
        // bot's, which a gateway serving several profiles finds it under
        // (issue 2281).
        let owner = sessionProfiles[parentSessionId]
        if let named = owner ?? profile, !named.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            params["profile"] = named
        }
        if let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            params["cwd"] = cwd
            // The same provenance as createSession: a branched project chat
            // must land in its project even on a gateway whose named profile
            // configures `terminal.cwd` (issue 4001, from 3910).
            if !gatewayRefusesCwdExplicit { params["cwd_explicit"] = true }
        }
        let result: AnyCodable
        do {
            result = try await rpc("session.create", params: params)
        } catch let error as RpcError where params["cwd_explicit"] != nil && error.refusesUnknownParam("cwd_explicit") {
            // An older Hermes refuses the unknown key before running anything:
            // resend once without it and leave it out on later creates too.
            gatewayRefusesCwdExplicit = true
            let via = socketHolder
            via.gatewayRefusesCwdExplicit = true
            params.removeValue(forKey: "cwd_explicit")
            result = try await rpc("session.create", params: params)
        }
        let object = result.objectValue ?? [:]
        let sessionId = object["session_id"]?.stringValue ?? ""
        guard !sessionId.isEmpty else { throw HermesError.invalidResponse }
        let stored = object["stored_session_id"]?.stringValue
        if let owner { noteSessionProfile(owner, for: [sessionId, stored]) }
        return (
            sessionId,
            stored,
            object["profile"]?.stringValue ?? object["profile_id"]?.stringValue
        )
    }

    /// The authority branches a stored chat in place (`session.mutate`
    /// `branch`), keeping its rows through the selected reply's own row,
    /// rather than taking a copy of the history from the client.
    private func authorityBranch(
        parentSessionId: String,
        messages: [SessionBranchMessage],
        title: String
    ) async throws -> (sessionId: String, storedSessionId: String?, profile: String?) {
        var payload: [String: Any] = ["title": title]
        if let rowId = messages.last?.rowId {
            payload["through_message_id"] = rowId
        } else if !(messages.last?.isNewest ?? false) {
            // Without the reply's row the branch would keep everything
            // after it too: reopening the chat reads the rows' ids.
            throw BranchPointUnknownError()
        }
        let result = try await authorityMutation(
            sessionId: parentSessionId, operation: "branch", payload: payload, fencesGeneration: true
        )
        let object = result.objectValue ?? [:]
        guard let sessionId = object["branched_session_id"]?.stringValue, !sessionId.isEmpty else {
            throw HermesError.invalidResponse
        }
        // The branch is kept in its parent's profile.
        if let owner = sessionProfiles[parentSessionId] { noteSessionProfile(owner, for: [sessionId]) }
        return (sessionId, sessionId, nil)
    }

    func setSessionTitle(_ sessionId: String, title: String, profile: String? = nil) async throws {
        var params: [String: Any] = [
            "session_id": sessionId,
            "title": title
        ]
        // The gateway's `session.title` is session-scoped (the db comes from
        // the resolved session's own profile home), so this param is inert
        // on the wire — it is carried to keep the bot chat's RPCs uniformly
        // self-describing about the profile they address.
        if let profile, !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            params["profile"] = profile
        }
        // The authority has no `session.title`: a rename is a mutation.
        if !speaksSessionAuthority {
            do {
                _ = try await rpc("session.title", params: params)
                return
            } catch let error as RpcError where speaksSessionAuthority && error.refusesShape {}
        }
        _ = try await authorityMutation(sessionId: sessionId, operation: "rename", payload: ["title": title], profile: profile)
    }

    /// Reads the gateway's current title without guessing from the local
    /// catalog. This is particularly important for profile-scoped sessions,
    /// whose title can be updated asynchronously by Hermes.
    func sessionTitle(_ sessionId: String, profile: String? = nil) async throws -> String? {
        let result = try await sessionMetadata(sessionId, profile: profile)
        let title = result.objectValue?["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (title?.isEmpty == false) ? title : nil
    }

    /// A read-only check of a runtime the active registry has never listed.
    /// The authority's info says whether its turn runs; the dashboard's
    /// title read only proves the runtime exists, so its answer is unknown.
    /// A missing session throws as it does for the title read. Neither read
    /// resumes the chat or takes over its transport.
    func sessionRunning(_ sessionId: String, profile: String? = nil) async throws -> Bool? {
        let result = try await sessionMetadata(sessionId, profile: profile)
        guard let object = result.objectValue else { throw HermesError.invalidResponse }
        return object["running"]?.boolValue ?? object["info"]?.objectValue?["running"]?.boolValue
    }

    /// The session's runtime as the authority's read-only `session.info`
    /// reports it now (its model and provider included), for a route Hermes
    /// changed mid-turn (a fallback, issue 4432). Nil on the dashboard's
    /// gateway, whose `session.title` names no model. Never resumes the chat.
    func sessionRuntimeSnapshot(_ sessionId: String, profile: String? = nil) async throws -> SessionRuntimeSnapshot? {
        guard speaksSessionAuthority else { return nil }
        guard let object = try await sessionMetadata(sessionId, profile: profile).objectValue else {
            throw HermesError.invalidResponse
        }
        return SessionRuntimeSnapshot(object: object["info"]?.objectValue ?? object)
    }

    private func sessionMetadata(_ sessionId: String, profile: String?) async throws -> AnyCodable {
        var params: [String: Any] = ["session_id": sessionId]
        if let profile, !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            params["profile"] = profile
        }
        // The authority has no `session.title`: its `session.info` names it.
        return try await shapedRPC { authority in
            GatewayRequest(method: authority ? "session.info" : "session.title", params: params)
        }
    }

    /// A stateless one-shot request on the profile's `task` backend (no
    /// session lends its model, nothing is added to any history). Used for
    /// saved voice calls' titles and resume summaries.
    func oneshot(
        task: String,
        instructions: String,
        input: String,
        profile: String?,
        maxTokens: Int = 500
    ) async throws -> String? {
        var params: [String: Any] = [
            "task": task,
            "instructions": instructions,
            "input": input,
            "max_tokens": maxTokens,
            "temperature": 0.3
        ]
        if let profile, !profile.isEmpty { params["profile"] = profile }
        let result = try await rpc("llm.oneshot", params: params, timeout: Self.titleGenerationTimeout)
        let text = result.objectValue?["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty == false) ? text : nil
    }

    /// Hermes' one-shot endpoint uses the configured title-capable model but
    /// does not add a message to the conversation history.
    func generateSessionTitle(
        _ sessionId: String,
        userMessage: String,
        assistantMessage: String,
        language: String? = nil
    ) async throws -> String? {
        let requestedLanguage = language?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let languageInstruction = requestedLanguage.isEmpty
            ? "Write the title in the same language the user is writing in."
            : "Write the title in \(requestedLanguage)."
        let userSnippet = String(userMessage.prefix(500))
        let assistantSnippet = String(assistantMessage.prefix(500))
        let result = try await rpc("llm.oneshot", params: [
            "session_id": sessionId,
            "task": "title_generation",
            "instructions": "Generate a short, descriptive title (3-7 words) for a conversation that starts with the following exchange. The title should capture the main topic or intent. \(languageInstruction) Return ONLY the title text, nothing else. No quotes, no punctuation at the end, no prefixes.",
            "input": "User: \(userSnippet)\n\nAssistant: \(assistantSnippet)",
            "max_tokens": 500,
            "temperature": 0.3
        ], timeout: Self.titleGenerationTimeout)
        return result.objectValue?["text"]?.stringValue
    }

    /// The gateway's answer is meaningful and must not be discarded: an idle
    /// session returns `{"status": "streaming"}`, while a busy session never
    /// rejects — it applies the configured busy policy and reports
    /// `steered`/`redirected`/`queued`. A lost RPC acknowledgement (timeout,
    /// socket death after the bytes reached Hermes) leaves the turn running
    /// server-side; upstream's own clients recover that case by querying the
    /// authoritative session state instead of blindly re-submitting.
    ///
    /// `surface` names where the turn came from (`voice-live` for a spoken
    /// turn). Hermes adds its spoken-reply note to the model input only, so
    /// the persisted user row stays what the user said; older gateways
    /// ignore the key.
    ///
    /// `voiceTurn` marks a spoken voice-conversation turn, which Hermes runs
    /// on its `auxiliary.voice_chat` model (reasoning off by default). A
    /// gateway from before that slot refuses the unknown key with `4000`
    /// before anything runs, so the turn is resent once without it and the
    /// key is dropped for this client from then on.
    /// `queued` is Queue (#842): with a turn running, Hermes keeps the
    /// message as the next turn, on its side, instead of steering or
    /// interrupting with it. A gateway that refuses the key is never sent
    /// the message without it, which would steer or interrupt instead.
    /// `stopping` is Interrupt for a message with files: the turn
    /// (`interruptibleAdmission`) the authority stops once it has the
    /// message, which then goes next. A Hermes from before that key (1.0.7)
    /// refuses it before anything runs, and gets the message as Queue.
    func sendPrompt(
        _ sessionId: String,
        text: String,
        surface: String? = nil,
        voiceTurn: Bool = false,
        queued: Bool = false,
        stopping: String? = nil,
        hidden: Bool = false,
        titlePreview: String? = nil,
        media: PromptMedia? = nil,
        receipt: PromptReceipt? = nil
    ) async throws -> PromptSubmissionOutcome {
        var params: [String: Any] = [
            "session_id": sessionId,
            "text": text
        ]
        if let surface { params["surface"] = surface }
        // What Hermes titles a new chat from when the message is a long
        // paste's file, as Hermes Desktop sends it. Only the title reads it.
        let sendsTitlePreview = titlePreview != nil && !gatewayRefusesTitlePreview
        if sendsTitlePreview, let titlePreview { params["title_preview"] = titlePreview }
        // Seen by the model, never shown as the user's (Predictive follow-ups).
        if hidden {
            guard !gatewayRefusesHiddenPrompts else { throw HiddenPromptUnsupportedError() }
            params["display_kind"] = "hidden"
        }
        let marksVoiceTurn = voiceTurn && !gatewayRefusesVoiceTurn
        if marksVoiceTurn { params["voice_turn"] = true }
        if queued {
            guard !gatewayRefusesQueued else { throw QueueUnsupportedError() }
            params["queued"] = true
        }
        // The authority admits a prompt by its own id: this call's own
        // resends (a refused key, a reshape) reuse it, and so does the
        // user's next send of the same words in that chat after one whose
        // reply never came back, so one Hermes already admitted is that
        // admission again, never a second copy. Any other send is new.
        // Only within a few minutes: a later send of the same words is the
        // user meaning them again, never the lost one.
        let key = RetryKey(server: connection.baseUrl, profile: sessionProfile(for: sessionId) ?? profile,
                           session: sessionId)
        // One snapshot for this invocation and all its existing shape retries.
        let stagedImages = try media?.take(for: self, session: sessionId, hidden: hidden) ?? []
        let paths = stagedImages.compactMap { $0["path"] }
        let now = Date()
        Self.unansweredSubmissions = Self.unansweredSubmissions.filter {
            now.timeIntervalSince($0.value.at) < Self.unansweredSubmissionWindow
        }
        // Only the very next unchanged send can be an implicit retry. Once
        // the user sends something else, repeating earlier words is new.
        let prior = Self.unansweredSubmissions[key]
        let reuses = !hidden && !voiceTurn && prior?.text == text && prior?.stagedPaths == paths
        let submissionID = reuses ? prior!.id : UUID().uuidString.lowercased()
        if !hidden && !reuses {
            Self.unansweredSubmissions[key] = voiceTurn ? nil : UnansweredPrompt(
                id: submissionID, at: now, text: text, stagedPaths: paths
            )
        }
        var sentToAuthority = false
        // Read before each send, from the client sending it: an idle send's
        // own turn can start before its receipt comes back.
        var joinsRunningTurn = false
        // An older Hermes refuses one unknown key at a time: each optional
        // key it refuses goes, and the prompt is resent, until it's taken.
        var answer: AnyCodable?
        // Resumed on this socket once already for this send (`asksForResume`).
        var resumedForSend = false
        // Whether this try said "no files", and whether the send now goes
        // without saying so (an older Hermes refused it).
        var saidNoAttachments = false
        var omitsNoAttachments = false
        var stopped = stopping
        while answer == nil {
            do {
                let current = params
                let stops = stopped
                // A resend after a switch the call went on across handed the
                // socket on: it goes where the socket is now, as the first
                // send's answer did.
                let via = socketHolder
                joinsRunningTurn = via.authorityRunningSessions.contains(sessionId)
                answer = try await via.shapedRPC(timeout: Self.promptSubmitTimeout) { authority in
                    if !stagedImages.isEmpty {
                        guard authority else { throw MediaNotSent() }
                        try media?.verify(via, session: sessionId)
                    }
                    sentToAuthority = authority
                    saidNoAttachments = false
                    var shaped = current
                    if authority {
                        shaped["submission_id"] = submissionID
                        receipt?.submissionID = submissionID
                        // Omitting this key asks Hermes to adopt any pending upload
                        // on this socket. Null explicitly means none. An empty array
                        // is invalid, and the dashboard does not accept this field.
                        if !stagedImages.isEmpty {
                            shaped["attachments"] = stagedImages
                        } else if !omitsNoAttachments, !via.gatewayRefusesNoAttachments {
                            shaped["attachments"] = NSNull()
                            saidNoAttachments = true
                        }
                        receipt?.stopsTurn = stops != nil
                        if let stops {
                            // The authority takes one or the other.
                            shaped["interrupt_admission_id"] = stops
                            shaped.removeValue(forKey: "queued")
                        }
                    }
                    return GatewayRequest(method: "prompt.submit", params: shaped)
                }
            } catch let error as RpcError where params["voice_turn"] != nil && error.refusesUnknownParam("voice_turn") {
                gatewayRefusesVoiceTurn = true
                // And where the socket is now, should it have moved on meanwhile (issue 3538).
                socketHolder.gatewayRefusesVoiceTurn = true
                params.removeValue(forKey: "voice_turn")
            } catch let error as RpcError where params["title_preview"] != nil && error.refusesUnknownParam("title_preview") {
                // A Hermes from before title previews: the prompt goes without.
                gatewayRefusesTitlePreview = true
                socketHolder.gatewayRefusesTitlePreview = true
                params.removeValue(forKey: "title_preview")
            } catch let error as RpcError where saidNoAttachments && !omitsNoAttachments
                && (error.refusesUnknownParam("attachments")
                    || (error.code == 4001 && error.reason == "invalid_params" && error.fields == nil)) {
                // A Hermes that takes only a list there: a message with no
                // files goes without the key, as it did before. Kept for the
                // sends after it only once Hermes takes this one: a refusal
                // that names no field may have been about something else.
                omitsNoAttachments = true
            } catch let error as RpcError where stopped != nil && error.refusesUnknownParam("interrupt_admission_id") {
                // Nothing was admitted: the same send, under the same id, waits its turn.
                stopped = nil
            } catch let error as RpcError where queued && error.refusesUnknownParam("queued") {
                gatewayRefusesQueued = true
                socketHolder.gatewayRefusesQueued = true
                throw QueueUnsupportedError()
            } catch let error as RpcError where hidden && error.refusesUnknownParam("display_kind") {
                // Never resent without it: that would show Conduit's nudge as
                // the user's own message.
                gatewayRefusesHiddenPrompts = true
                socketHolder.gatewayRefusesHiddenPrompts = true
                throw HiddenPromptUnsupportedError()
            } catch let refusal as RpcError where refusal.asksForResume && !resumedForSend {
                // This socket never opened the chat (a reconnect since, a
                // call's own chat in between): it opens it, once, and the
                // same send goes again, under the same id. The refused one
                // was never admitted, so it can't run twice (notifier 1433).
                resumedForSend = true
                do {
                    _ = try await socketHolder.resumeSessionObject(sessionId, omitMessages: true)
                } catch {
                    Self.forgetUnansweredSubmission(submissionID, for: sessionId)
                    throw refusal
                }
            } catch let error as RpcError {
                // Refused: Hermes admitted nothing under that id.
                Self.forgetUnansweredSubmission(submissionID, for: sessionId)
                throw error
            }
        }
        if omitsNoAttachments {
            gatewayRefusesNoAttachments = true
            socketHolder.gatewayRefusesNoAttachments = true
        }
        let result = answer ?? AnyCodable.null
        Self.forgetUnansweredSubmission(submissionID, for: sessionId)
        // `hermes dashboard` hands a send into a turn the gateway runs to
        // the gateway's queue and names the admission (`forwarded`); its
        // other sends start here, with none (Eric, 2026-11-27).
        let forwarded = result.objectValue?["forwarded"]?.boolValue == true
        if !hidden, sentToAuthority || speaksSessionAuthority || forwarded,
           let admission = result.objectValue?["admission_id"]?.stringValue, !admission.isEmpty {
            receipt?.admissionID = admission
            SubmissionReceipts.current?.note(admission)
        }
        // Read by the server that answered: a send built before the ready was
        // read but taken by the authority is still its admission receipt.
        if sentToAuthority || speaksSessionAuthority {
            // An admission receipt: `queued` is its place in the session's
            // line whether a turn runs or not. The authority has no busy
            // policy of its own: a send into a running turn waits for the
            // next one, so it reads as held, like a Queue send.
            noteAuthorityFences(
                sessionId: sessionId,
                generation: Self.exactIntValue(result.objectValue?["execution_generation"]),
                revision: nil
            )
            // A Queue send into a chat this socket saw idle starts at once.
            return joinsRunningTurn ? .queued : .accepted
        }
        return PromptSubmissionOutcome(
            gatewayStatus: result.objectValue?["status"]?.stringValue
        )
    }

    /// Set once this gateway refused `prompt.submit`'s `voice_turn` key
    /// (a Hermes from before `auxiliary.voice_chat`).
    private var gatewayRefusesVoiceTurn = false

    // MARK: - The session authority's queue

    /// A queue verb asked of a server that keeps no queue (`hermes dashboard`).
    struct QueueVerbsUnsupportedError: Error {}

    /// Withdraws a queued message: it never runs. One whose turn started
    /// meanwhile is stopped in the same call.
    func cancelQueuedPrompt(_ sessionId: String, admissionID: String) async throws -> QueuedPromptReceipt {
        try await queueVerb("prompt.cancel", ["session_id": sessionId, "admission_id": admissionID])
    }

    /// Replaces a queued message's words: Hermes withdraws it and queues the
    /// edit as a new message at the back of the line, in one write.
    /// `submissionID` is the edit's own: a retry of one whose reply was lost
    /// sends the same, and Hermes answers the edit it already made.
    func replaceQueuedPrompt(
        _ sessionId: String, admissionID: String, text: String, submissionID: String
    ) async throws -> QueuedPromptReceipt {
        try await queueVerb("prompt.replace_queued", [
            "session_id": sessionId, "admission_id": admissionID,
            "submission_id": submissionID, "text": text
        ])
    }

    /// Sends a queued message into the running turn now, as a steer: it
    /// never also runs as its own. Refused (`steer_unavailable`,
    /// `admission_started`, `session_idle`), it stays queued.
    func sendQueuedPromptNow(_ sessionId: String, admissionID: String) async throws -> QueuedPromptReceipt {
        try await queueVerb("prompt.steer_queued", ["session_id": sessionId, "admission_id": admissionID])
    }

    /// Discards a turn a gateway restart cut off (`unknown`), by the turn it
    /// ran as: Hermes settles it as interrupted, never runs it again, and the
    /// messages waiting behind it go on.
    func discardLostPrompt(_ sessionId: String, admissionID: String, generation: Int) async throws -> QueuedPromptReceipt {
        try await queueVerb("prompt.resolve_unknown", [
            "session_id": sessionId, "admission_id": admissionID, "execution_generation": generation
        ])
    }

    /// The chat's queue as Hermes holds it now (a resume, no rows): nil on a
    /// server without one.
    func queuedPrompts(_ sessionId: String, profile: String? = nil) async throws -> [QueuedPrompt]? {
        guard speaksSessionAuthority else { return nil }
        let object = try await resumeSessionObject(sessionId, omitMessages: true, profile: profile)
        return QueuedPrompt.list(from: object["pending"])
    }

    /// Owned by one invocation, including its internal retries. Never infer a
    /// send's identity from the last call in a chat: replies can cross.
    @MainActor final class PromptReceipt {
        fileprivate(set) var submissionID: String?
        fileprivate(set) var admissionID: String?
        /// This send stops the running turn and goes next (`stopping`).
        fileprivate(set) var stopsTurn = false
        /// Its bubble, for a start that beats this receipt.
        var rowID: String?
        /// The start taken for this send's before anything named it. It may
        /// have been another client's: the receipt has the last word.
        var guessedStart: String?

        /// A send Hermes made itself (VoiceMessageArrival).
        func noteAdmission(_ admission: String?) { admissionID = admission }
        /// Hermes refused it or never got it: it stops nothing.
        func noteNotSent() { stopsTurn = false }
    }

    static func forgetUnansweredSubmission(_ submissionID: String, for sessionId: String) {
        if let key = unansweredSubmissions.first(where: { $0.key.session == sessionId && $0.value.id == submissionID })?.key {
            unansweredSubmissions.removeValue(forKey: key)
        }
    }

    /// Scoped like any chat request: another profile's chat (a Bot Chat)
    /// is found only under its own profile, and without it Hermes answers
    /// `not_found`. A Webapp that takes no `profile` on these verbs refuses
    /// it before anything runs, and gets them without it.
    private func queueVerb(_ method: String, _ params: [String: Any]) async throws -> QueuedPromptReceipt {
        guard speaksSessionAuthority else { throw QueueVerbsUnsupportedError() }
        do {
            return try await queueVerbOnce(method, params)
        } catch let refusal as RpcError where refusal.asksForResume {
            // A socket that never opened the chat, as for a send
            // (`asksForResume`): it opens it, and the verb goes again once.
            let via = socketHolder
            guard let sessionId = params["session_id"] as? String,
                  (try? await via.resumeSessionObject(sessionId, omitMessages: true)) != nil else { throw refusal }
            return try await via.queueVerbOnce(method, params)
        }
    }

    private func queueVerbOnce(_ method: String, _ params: [String: Any]) async throws -> QueuedPromptReceipt {
        let result: AnyCodable
        if gatewayRefusesQueueVerbProfile {
            result = try await rpc(method, params: params, scoped: false)
        } else {
            do {
                result = try await rpc(method, params: params)
            } catch let error as RpcError where (error.reason ?? error.message) == "invalid_params"
                && scopeParams(params)?["profile"] != nil
                // Only a refusal of the profile itself, or one naming no key: one
                // naming another key stands, never hidden behind a not_found.
                && (error.refusesUnknownParam("profile") || (error.fields ?? []).isEmpty) {
                // Taken without it: later queue verbs go without it at once, here
                // and where the socket is now, should it have moved on meanwhile;
                // the resend goes there too, as sendPrompt's does (issue 3538).
                gatewayRefusesQueueVerbProfile = true
                let via = socketHolder
                via.gatewayRefusesQueueVerbProfile = true
                result = try await via.rpc(method, params: params, scoped: false)
            }
        }
        return QueuedPromptReceipt(object: result.objectValue ?? [:])
    }

    /// Set once this Webapp refused a queue verb's `profile` and took it
    /// without one.
    private var gatewayRefusesQueueVerbProfile = false

    /// Set once this gateway refused `prompt.submit`'s `title_preview` key.
    private var gatewayRefusesTitlePreview = false

    /// Set once this gateway refused a null `attachments` on `prompt.submit`.
    private var gatewayRefusesNoAttachments = false

    /// Set once this gateway refused `prompt.submit`'s `queued` key.
    /// Internal so tests can stand in for that refusal.
    var gatewayRefusesQueued = false

    /// This gateway is known to refuse Queue.
    var refusesQueuedPrompts: Bool { gatewayRefusesQueued }

    /// Set once this gateway refused `prompt.submit`'s `display_kind`, so
    /// Predictive follow-ups stop asking on it. Internal so tests can stand
    /// in for that refusal.
    var gatewayRefusesHiddenPrompts = false

    /// Set once this gateway refused `session.create`'s `cwd_explicit` key.
    private var gatewayRefusesCwdExplicit = false

    /// A hidden prompt on a Hermes without `display_kind`.
    struct HiddenPromptUnsupportedError: Error {}

    /// A branch on the authority names its reply by the row id Hermes gave
    /// it; a reply whose id never arrived (its completion missed in the
    /// background) gets it when the chat is read again.
    struct BranchPointUnknownError: LocalizedError {
        var errorDescription: String? {
            AppLocalization.string("Open the chat again to branch from this reply.", table: .connection)
        }
    }

    /// Queue on a Hermes without `prompt.submit`'s `queued` key.
    struct QueueUnsupportedError: LocalizedError {
        var errorDescription: String? {
            AppLocalization.string("This Hermes can't queue messages. Update Hermes, or touch and hold send to steer or interrupt instead.", table: .connection)
        }

        /// Attachments have no steer or interrupt to fall back on.
        static var attachmentsMessage: String {
            AppLocalization.string("This Hermes can't queue attachments. Update Hermes, or send them once the reply has finished.", table: .connection)
        }
    }

    /// Read-only liveness probe against the gateway's in-memory runtime
    /// registry (`session.active_list`). Unlike `session.resume` this does not
    /// switch, rebind, or mutate the session, and it is authoritative about
    /// absence: a runtime that has ended (turn complete + transport gone, or
    /// a gateway restart) is no longer listed. The empty parameter map is
    /// load-bearing: `scopeParams` collapses it to an argument-free request
    /// under the default profile (non-default profiles add only the gateway
    /// `profile` context). Older gateways without the method throw `RpcError`;
    /// callers degrade to resume-based recovery.
    func activeSessions(inProfile: String? = nil) async throws -> [LiveSessionStatus] {
        // An explicit profile reads another profile's registry (a voice job
        // running on a bot); the client's own scope still applies otherwise.
        let result = try await rpc(
            "session.active_list",
            params: inProfile.map { ["profile": $0] as [String: Any] } ?? [:],
            timeout: Self.livenessProbeTimeout
        )
        let rows = result.objectValue?["sessions"]?.arrayValue ?? []
        return rows.compactMap { LiveSessionStatus(from: $0.objectValue ?? [:]) }
    }

    /// `profile` is the chat's own (a bot chat's), for the authority's
    /// stale-turn read; nil is the client's.
    func steer(_ sessionId: String, text: String, profile: String? = nil, voiceFollowUp: Bool = false) async throws {
        guard let result = try await turnControl("session.steer", sessionId: sessionId, text: text, profile: profile).result else {
            throw HermesError.steerRejected
        }
        let status = try correctionStatus(result, voiceFollowUp: voiceFollowUp)
        if status == "rejected" { throw HermesError.steerRejected }
    }

    func redirect(_ sessionId: String, text: String, profile: String? = nil, voiceFollowUp: Bool = false) async throws -> SessionRedirectOutcome {
        guard let result = try await turnControl("session.redirect", sessionId: sessionId, text: text, profile: profile).result else {
            return .rejected
        }
        return SessionRedirectOutcome(gatewayStatus: try correctionStatus(result, voiceFollowUp: voiceFollowUp))
    }

    /// The authority can reject after handing the words to a live agent.
    /// Only explicit non-delivery permits voice to send them again. Legacy
    /// dashboard refusals carry neither authority field and remain definitive.
    private func correctionStatus(_ result: AnyCodable, voiceFollowUp: Bool) throws -> String? {
        guard let reply = result.objectValue, let status = reply["status"]?.stringValue else { return nil }
        guard voiceFollowUp, status.lowercased() == "rejected" else { return status }
        let delivered = reply["delivered"]?.boolValue
        if delivered != false, delivered == true || reply["execution_generation"] != nil || reply["authority_epoch"] != nil {
            throw HermesError.invalidResponse
        }
        return "rejected"
    }

    /// The admission a message with files may stop (`sendPrompt`'s
    /// `stopping`): the turn running now, by the row the chat's snapshot
    /// lists as started. Read before the files go up, so a slow upload
    /// never stops a turn that began meanwhile. Nil where nothing should be
    /// stopped, and the message waits its turn: `hermes dashboard`, no turn
    /// running, one that waits on an answer of the user's (an approval, a
    /// question, a password: `prompts` and `open_requests`), one Hermes
    /// doesn't name, or a read that failed.
    func interruptibleAdmission(_ sessionId: String, profile: String? = nil) async -> String? {
        guard speaksSessionAuthority,
              let snapshot = try? await resumeSessionObject(sessionId, omitMessages: true, profile: profile),
              snapshot["running"]?.boolValue == true,
              snapshot["prompts"]?.arrayValue?.isEmpty ?? true,
              snapshot["open_requests"]?.arrayValue?.isEmpty ?? true else { return nil }
        // A message on its way into the running turn is listed as started
        // too: it isn't the turn.
        let turn = snapshot["pending"]?.arrayValue?.compactMap(\.objectValue).first {
            $0["status"]?.stringValue == "started" && $0["steering"]?.boolValue != true
        }
        guard let admission = turn?["admission_id"]?.stringValue, !admission.isEmpty else { return nil }
        return admission
    }

    /// Returns the turn the interrupt that went through named, by its
    /// execution generation: after a `stale_generation` refusal that is the
    /// one Hermes gave on reading the chat again, which can differ from the
    /// one this socket had. Nil when no interrupt went through (no turn ran)
    /// and on `hermes dashboard`, which numbers no turns.
    @discardableResult
    func cancel(_ sessionId: String, profile: String? = nil) async throws -> Int? {
        // Nil: no turn is running, so there is nothing to stop.
        let control = try await turnControl("session.interrupt", sessionId: sessionId, profile: profile)
        // Stopped: the stopped turn ends right after, and a send then starts
        // as soon as it does, so it reads as a turn of its own rather than
        // waiting on an end this socket may never see. A turn that started
        // while the interrupt was in flight is newer than the one it named,
        // and still runs.
        if let stopped = control.generation, let newest = executionGenerations[sessionId], newest > stopped {
            return stopped
        }
        // Nothing went through: the session read already ended the turn it
        // found idle, and a newer one may have started under another name.
        guard control.result != nil else { return nil }
        endRunningTurn(of: sessionId, through: control.generation)
        return control.generation
    }

    /// A steer, redirect or interrupt of the running turn. The authority
    /// names the turn by its generation; one it doesn't know as running
    /// (`stale_generation`) is read again from the session, and the
    /// control goes once more if a turn still runs. A nil result when none
    /// does: the turn ended first, the dashboard's `rejected`. `generation`
    /// is the turn the control that went through named (nil on the
    /// dashboard, or when none went through), read as it was sent, since
    /// another turn's events can move this socket's number meanwhile.
    private func turnControl(
        _ method: String, sessionId: String, text: String? = nil, profile: String? = nil
    ) async throws -> (result: AnyCodable?, generation: Int?) {
        func dashboardRequest() -> GatewayRequest {
            var params: [String: Any] = ["session_id": sessionId]
            if let text { params["text"] = text }
            return GatewayRequest(method: method, params: params)
        }
        do {
            var named: Int?
            let result = try await shapedRPC { [self] authority in
                guard authority else { return dashboardRequest() }
                named = executionGenerations[sessionId]
                return authorityControl(method, sessionId: sessionId, text: text)
            }
            return (result, named)
        } catch let error as RpcError where error.reason == "stale_generation" {
            // A bot chat is only found under its own profile.
            let snapshot = try await resumeSessionObject(sessionId, omitMessages: true, profile: profile)
            guard snapshot["running"]?.boolValue == true else {
                endRunningTurn(of: sessionId, through: Self.exactIntValue(snapshot["execution_generation"]))
                return (nil, nil)
            }
            // The authority's word on the running turn, even below what this
            // socket had: the control names it as Hermes does.
            guard let generation = Self.exactIntValue(snapshot["execution_generation"]) else {
                // A turn runs but the chat doesn't name it: sending the
                // refused turn again would read as no turn running. The
                // refusal stands, and the chat still reads as running.
                throw error
            }
            // The control names it; the chat's own numbers stay, so a turn
            // whose start came while the read was out still reads as running
            // under every name, and a refusal below ends only this one.
            do {
                let request = authorityControl(method, sessionId: sessionId, text: text, generation: generation)
                return (try await rpc(request.method, params: request.params), generation)
            } catch let error as RpcError where error.reason == "stale_generation" {
                // No turn runs after all: a send there starts one, not held.
                endRunningTurn(of: sessionId, through: generation)
                return (nil, nil)
            }
        }
    }

    /// Outcome of `clarify.respond`. Batch questions report the gateway's
    /// authoritative `remaining` list so the caller can tell a per-question
    /// lock from full completion; `expired` is a successful RPC whose status
    /// says the request timed out server-side (the clarify bridge sets
    /// `allow_expired`, so a late answer never errors) and must not read as
    /// success. `remaining` keeps the wire's presence semantics: an explicit
    /// empty list confirms completion, while an omitted field (older or
    /// minimal gateways) carries no sibling information at all.
    enum ClarifyResponseOutcome: Equatable {
        case accepted(remaining: [String]?)
        case expired
        /// The session authority's `already_resolved`: another surface
        /// answered first, so this answer wasn't taken.
        case answeredElsewhere
        /// The session authority no longer waits on it: the turn that asked
        /// ended (`stale_generation`) or the chat no longer lists it. Not a
        /// timeout, so it isn't told as one.
        case ended

        /// Hermes no longer waits on it, whatever the reason.
        var isExpired: Bool {
            if case .accepted = self { return false }
            return true
        }

        /// True only on an explicit `remaining: []` — the gateway's own
        /// confirmation that every question is resolved. An omitted
        /// remaining field must never be inferred as completion.
        var requestCompleted: Bool {
            switch self {
            case .accepted(let remaining): return remaining?.isEmpty == true
            case .expired, .answeredElsewhere, .ended: return false
            }
        }
    }

    /// Answers one clarification. Batch questions pass their gateway `qid` as
    /// `questionId` for the per-question lock (`{"status": "ok",
    /// "remaining": [...]}`). Omitting `questionId` keeps the legacy
    /// request-level response — still required for push-relay cards, request
    /// cancellation, and harmless for single-question gateways, which ignore
    /// the extra parameter.
    func respondToClarification(
        requestId: String,
        answer: String,
        questionId: String? = nil,
        sessionId: String? = nil,
        profile: String? = nil,
        requireReceipt: Bool = false
    ) async throws -> ClarifyResponseOutcome {
        let session = sessionId ?? clarifySessions[requestId] ?? authorityPromptSessions[requestId]
        let outcome = try await sendClarificationAnswer(requestId: requestId, answer: answer, questionId: questionId,
                                                        sessionId: sessionId, profile: profile, requireReceipt: requireReceipt)
        if case .accepted(let remaining) = outcome, let session, !session.isEmpty,
           remaining?.isEmpty ?? (questionId == nil) {
            socketHolder.onEvent?(.jobPromptClosed(sessionId: session, requestID: requestId, approval: false, continues: true))
        }
        return outcome
    }

    private func sendClarificationAnswer(
        requestId: String,
        answer: String,
        questionId: String? = nil,
        sessionId: String? = nil,
        profile: String? = nil,
        requireReceipt: Bool = false
    ) async throws -> ClarifyResponseOutcome {
        // A prompt the authority asked is answered there, even if a resume
        // also listed its id among `open_requests`.
        if isServerRequestID(requestId), authorityPrompts[requestId] == nil {
            return try await respondToClarifyServerRequest(
                requestId: requestId,
                answer: answer,
                questionId: questionId,
                requireReceipt: requireReceipt
            )
        }
        var authorityPrompt = authorityPrompts[requestId]
        if authorityPrompt == nil, speaksSessionAuthority,
           let sessionId = authorityPromptSessions[requestId] ?? sessionId, !sessionId.isEmpty {
            // A card this socket never saw asked (shown before a reconnect):
            // the chat's resume lists the prompts Hermes still waits on, with
            // the turn that asked. One it no longer lists was answered or
            // ended.
            // A bot chat is only found under its own profile.
            try await readPromptsBeforeAnswer(sessionId, profile: profile)
            authorityPrompt = authorityPrompts[requestId]
            if authorityPrompt == nil {
                // Nothing says whose answer settled it, even one of ours that
                // got no word back: a turn that keeps running may have gone
                // on without it.
                unconfirmedAuthorityAnswers.remove(requestId)
                return .ended
            }
        }
        if authorityPrompt == nil, speaksSessionAuthority,
           !requestId.hasPrefix(PendingDecisionPayload.relayRequestPrefix) {
            // Neither seen asked nor in a chat it could be read from: the
            // authority refuses the dashboard's shape, and nothing here
            // says it still waits.
            return .ended
        }
        if let prompt = authorityPrompt {
            // The authority asks one question per prompt and names the
            // turn that asked; its answer settles that prompt.
            let result: AnyCodable
            // Cancelled before anything was written: nothing to remember.
            try Task.checkCancellation()
            let sendWatch = SendWatch()
            do {
                var params: [String: Any] = [
                    "session_id": prompt.sessionId,
                    "execution_generation": prompt.generation,
                    "prompt_id": requestId,
                    "answer": answer
                ]
                // Named as the approval answer names it: a bot chat's own profile.
                if let profile, !profile.isEmpty { params["profile"] = profile }
                let sent = params
                result = try await AuthorityAnswerSend.$watch.withValue(sendWatch) {
                    try await self.rpc("clarify.respond", params: sent)
                }
            } catch let error as RpcError {
                if error.reason == "stale_generation" {
                    // The turn that asked has ended: Hermes no longer waits.
                    unconfirmedAuthorityAnswers.remove(requestId)
                    authorityPrompts.removeValue(forKey: requestId)
                    authorityPromptSessions.removeValue(forKey: requestId)
                    return .ended
                }
                // Refused outright: nothing was taken.
                unconfirmedAuthorityAnswers.remove(requestId)
                throw error
            } catch HermesError.notConnected {
                // Never written: nothing was taken.
                throw HermesError.notConnected
            } catch {
                // No word back: it may have been taken, unless the socket
                // refused the frame.
                if !sendWatch.unwritten { unconfirmedAuthorityAnswers.insert(requestId) }
                throw error
            }
            let retried = unconfirmedAuthorityAnswers.remove(requestId) != nil
            authorityPrompts.removeValue(forKey: requestId)
            authorityPromptSessions.removeValue(forKey: requestId)
            switch result.objectValue?["status"]?.stringValue?.lowercased() {
            case "resolved": return .accepted(remaining: [])
            // Another surface answered first, so this answer wasn't taken.
            // After an earlier send that got no word back, it may have been
            // ours or a timeout's: nothing says which, so no longer active.
            case "already_resolved": return retried ? .ended : .answeredElsewhere
            // Any other word isn't a timeout either: no longer active.
            default: return .ended
            }
        }
        var params: [String: Any] = [
            "request_id": requestId,
            "answer": answer
        ]
        if let questionId, !questionId.isEmpty {
            params["question_id"] = questionId
        }
        let result: AnyCodable
        let builtForDashboard = !speaksSessionAuthority
        do {
            result = try await rpc("clarify.respond", params: params)
        } catch let error as RpcError where builtForDashboard && speaksSessionAuthority && error.refusesShape {
            // Sent before the ready was read, to the authority, which refuses
            // this shape before anything runs: answer it in its own.
            return try await sendClarificationAnswer(
                requestId: requestId, answer: answer, questionId: questionId, sessionId: sessionId, profile: profile,
                requireReceipt: requireReceipt
            )
        }
        let status = result.objectValue?["status"]?.stringValue?.lowercased()
        if status == "expired" {
            return .expired
        }
        if requireReceipt, status != "ok" && status != "resolved" { return .ended }
        // Presence matters: `remaining` omitted and `remaining: []` are
        // different protocol states.
        let remaining: [String]? = result.objectValue?["remaining"]?.arrayValue.map {
            $0.compactMap(\.stringValue)
        }
        return .accepted(remaining: remaining)
    }

    /// Answers a `clarify` server request (Hermes #110521). A batch
    /// question locks through `clarify.lock`, whose reply has the same
    /// `{status, remaining}` shape as the legacy `clarify.respond`; the last
    /// lock resolves the request server-side. A single question is answered
    /// with the response frame itself — `{answer}` under the request's id —
    /// which the gateway never acknowledges, so the outcome carries no
    /// `remaining` list.
    private func respondToClarifyServerRequest(
        requestId: String,
        answer: String,
        questionId: String?,
        requireReceipt: Bool = false
    ) async throws -> ClarifyResponseOutcome {
        guard let questionId, !questionId.isEmpty else {
            guard !requireReceipt else { return .ended }
            try await sendServerRequestResult(id: requestId, result: ["answer": answer])
            clarifySessions.removeValue(forKey: requestId)
            return .accepted(remaining: nil)
        }
        let result = try await rpc(
            "clarify.lock",
            params: ["request_id": requestId, "question_id": questionId, "answer": answer]
        )
        let status = result.objectValue?["status"]?.stringValue?.lowercased()
        if status == "expired" {
            openServerRequestIDs.remove(requestId)
            clarifySessions.removeValue(forKey: requestId)
            return .expired
        }
        if requireReceipt, status != "ok" { return .ended }
        let remaining: [String]? = result.objectValue?["remaining"]?.arrayValue.map {
            $0.compactMap(\.stringValue)
        }
        if remaining?.isEmpty == true {
            openServerRequestIDs.remove(requestId)
            clarifySessions.removeValue(forKey: requestId)
        }
        return .accepted(remaining: remaining)
    }

    /// `message.react`: sets, replaces or (same emoji, or nil) retracts the
    /// user's reaction. The row is named by its durable `row_id`; a live row
    /// that hasn't been reloaded yet names `newest_role` instead and Hermes
    /// resolves the newest row of that role. The reaction needs no turn of
    /// its own: the plugin hands it to the agent at the start of the chat's
    /// next turn (notifier reactions.py, issue 3439).
    func reactToMessage(
        sessionId: String,
        target: MessageReactionTarget,
        emoji: String?
    ) async throws -> MessageReactionResult {
        var params: [String: Any] = [
            "session_id": sessionId,
            "author": MessageReaction.userAuthor
        ]
        // An explicit null clears the reaction.
        params["emoji"] = emoji.map { $0 as Any } ?? NSNull()
        switch target {
        case .row(let rowId):
            params["row_id"] = rowId
        case .newest(let role):
            params["newest_role"] = role
        }
        let result = try await rpc("message.react", params: params)
        let object = result.objectValue ?? [:]
        guard let rowId = Self.exactIntValue(object["row_id"]), rowId > 0 else {
            throw HermesError.invalidResponse
        }
        return MessageReactionResult(
            rowId: rowId,
            reactions: MessageNormalizer.messageReactions(from: object["reactions"])
        )
    }

    /// Answers a sudo / secret / vault server request. `value` is
    /// sent once and never retained; an empty string tells Hermes the user
    /// skipped (the tool then proceeds without the value).
    func respondToInputPrompt(requestId: String, value: String) async throws {
        try await sendServerRequestResult(id: requestId, result: ["value": value])
        clarifySessions.removeValue(forKey: requestId)
    }

    /// What became of an approval answer.
    enum ApprovalResponseOutcome: Equatable {
        case accepted
        /// Nothing waits on it any more (timed out, or its turn ended).
        case noLongerWaiting
        /// The session authority's `already_resolved`: another surface
        /// answered first.
        case answeredElsewhere
        /// The session authority no longer waits on it: the turn that asked
        /// ended, or the chat no longer lists it. Not a timeout.
        case ended
    }

    func respondToApproval(
        sessionId: String,
        requestId: String? = nil,
        choice: String,
        profile: String? = nil
    ) async throws -> Bool {
        try await respondToApprovalOutcome(
            sessionId: sessionId, requestId: requestId, choice: choice, profile: profile
        ) == .accepted
    }

    func respondToApprovalOutcome(
        sessionId: String,
        requestId: String? = nil,
        choice: String,
        profile: String? = nil
    ) async throws -> ApprovalResponseOutcome {
        // The authority can broadcast settlement before returning the choice's
        // receipt. Hold only progress, never the card or the answer itself.
        let denial = choice == "deny" ? requestId : nil
        if let denial { socketHolder.onEvent?(.jobDenialPending(sessionId: sessionId, requestID: denial, pending: true)) }
        var accepted = false
        defer {
            if !accepted, let denial {
                socketHolder.onEvent?(.jobDenialPending(sessionId: sessionId, requestID: denial, pending: false))
            }
        }
        let outcome = try await sendApprovalAnswer(sessionId: sessionId, requestId: requestId, choice: choice, profile: profile)
        accepted = outcome == .accepted
        if accepted, let id = requestId, !id.isEmpty {
            socketHolder.onEvent?(.jobPromptClosed(sessionId: sessionId, requestID: id, approval: true, continues: choice != "deny"))
        }
        return outcome
    }

    private func sendApprovalAnswer(
        sessionId: String,
        requestId: String? = nil,
        choice: String,
        profile: String? = nil
    ) async throws -> ApprovalResponseOutcome {
        let trimmedRequestId = requestId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if speaksSessionAuthority, let trimmedRequestId, !trimmedRequestId.isEmpty {
            // The authority names the prompt and the turn that asked;
            // `already_resolved` is another surface's answer. A card this
            // socket didn't see asked (shown before a reconnect) reads its
            // prompt from the chat's resume, which lists the ones Hermes
            // still waits on; one it no longer lists was answered or ended.
            var cached = authorityPrompts[trimmedRequestId]
            if cached == nil {
                try await readPromptsBeforeAnswer(
                    authorityPromptSessions[trimmedRequestId] ?? sessionId, profile: profile
                )
                cached = authorityPrompts[trimmedRequestId]
            }
            guard let prompt = cached else {
                // Nothing says whose answer settled it, even one of ours that
                // got no word back: an approval that timed out is denied and
                // the turn goes on, so a running turn doesn't make it ours.
                unconfirmedAuthorityAnswers.remove(trimmedRequestId)
                return .ended
            }
            var params: [String: Any] = [
                "session_id": prompt.sessionId,
                "execution_generation": prompt.generation,
                "prompt_id": trimmedRequestId,
                "choice": choice
            ]
            if let profile, !profile.isEmpty { params["profile"] = profile }
            let result: AnyCodable
            // Cancelled before anything was written: nothing to remember.
            try Task.checkCancellation()
            let sendWatch = SendWatch()
            do {
                let sent = params
                result = try await AuthorityAnswerSend.$watch.withValue(sendWatch) {
                    try await self.rpc("approval.respond", params: sent)
                }
            } catch let error as RpcError {
                if error.reason == "stale_generation" {
                    // The turn that asked has ended: nothing to approve.
                    unconfirmedAuthorityAnswers.remove(trimmedRequestId)
                    authorityPrompts.removeValue(forKey: trimmedRequestId)
                    authorityPromptSessions.removeValue(forKey: trimmedRequestId)
                    return .ended
                }
                // Refused outright: nothing was taken.
                unconfirmedAuthorityAnswers.remove(trimmedRequestId)
                throw error
            } catch HermesError.notConnected {
                // Never written: nothing was taken.
                throw HermesError.notConnected
            } catch {
                // No word back: it may have been taken, unless the socket
                // refused the frame.
                if !sendWatch.unwritten { unconfirmedAuthorityAnswers.insert(trimmedRequestId) }
                throw error
            }
            let retried = unconfirmedAuthorityAnswers.remove(trimmedRequestId) != nil
            authorityPrompts.removeValue(forKey: trimmedRequestId)
            authorityPromptSessions.removeValue(forKey: trimmedRequestId)
            switch result.objectValue?["status"]?.stringValue?.lowercased() {
            case "resolved": return .accepted
            // After an earlier send that got no word back, it may have been
            // ours or a timeout's (denied, the turn going on): nothing says
            // which, so no longer active rather than approved or another's.
            case "already_resolved": return retried ? .ended : .answeredElsewhere
            // Any other word isn't a timeout either: no longer active.
            default: return .ended
            }
        }
        if speaksSessionAuthority {
            // The authority names every approval it asks, and AppState
            // matches an id-less card to its request by command before it
            // answers (legacyApprovalTarget). One still without an id can't
            // be told from another approval in the chat: nothing is sent.
            return .ended
        }
        var params: [String: Any] = [
            "choice": choice,
            "session_id": sessionId
        ]
        let hasRequestId = trimmedRequestId?.isEmpty == false
        if let trimmedRequestId, hasRequestId {
            params["request_id"] = trimmedRequestId
        }
        if let profile, !profile.isEmpty {
            params["profile"] = profile
        }
        let result: AnyCodable
        let builtForDashboard = !speaksSessionAuthority
        let sendWatch = SendWatch()
        do {
            let sent = params
            result = try await AuthorityAnswerSend.$watch.withValue(sendWatch) {
                try await self.rpc("approval.respond", params: sent)
            }
        } catch let error as RpcError where builtForDashboard && speaksSessionAuthority && error.refusesShape {
            // Sent before the ready was read, to the authority, which refuses
            // this shape before anything runs: answer it in its own.
            return try await sendApprovalAnswer(
                sessionId: sessionId, requestId: requestId, choice: choice, profile: profile
            )
        } catch HermesError.notConnected {
            // Never written (no socket, or one not ready): nothing was taken,
            // and the card can be answered again (issue 2333's review).
            throw AnswerNotSent(underlying: HermesError.notConnected)
        } catch let error where !(error is RpcError) && sendWatch.unwritten {
            // Cancelled before the write, or the socket refused the frame.
            throw AnswerNotSent(underlying: error)
        }
        // Current Hermes reports the number of queue entries resolved. Older
        // gateways omitted the field after a successful response to legacy
        // requestless approval calls.
        guard let object = result.objectValue else {
            throw HermesError.invalidResponse
        }
        guard let rawResolved = object["resolved"] else {
            if hasRequestId {
                throw HermesError.invalidResponse
            }
            return .accepted
        }
        guard let resolved = Self.exactIntValue(rawResolved), resolved >= 0 else {
            throw HermesError.invalidResponse
        }
        if let trimmedRequestId, hasRequestId {
            // Settled here; the gateway's `resolved` cancel would only find
            // a card that is no longer pending.
            approvalQueueIDs = approvalQueueIDs.filter { $0.value.queueID != trimmedRequestId }
        }
        return resolved > 0 ? .accepted : .noLongerWaiting
    }

    /// Returns every unresolved approval for one live Hermes session. Current
    /// Hermes scopes this method through `session_id`; bind payloads to that
    /// requested identity rather than trusting optional fields inside a row.
    func pendingApprovals(sessionId: String, profile: String? = nil) async throws -> [ApprovalActivity] {
        var params: [String: Any] = ["session_id": sessionId]
        if let profile, !profile.isEmpty {
            params["profile"] = profile
        }
        let result = try await rpc(
            "approval.pending",
            params: params,
            timeout: Self.pendingApprovalsTimeout
        )
        guard let object = result.objectValue,
              let approvalsValue = object["approvals"],
              let array = approvalsValue.arrayValue else {
            throw HermesError.invalidResponse
        }
        return array.compactMap { value in
            guard let payload = value.objectValue else { return nil }
            return MessageNormalizer.approvalActivity(from: payload, sessionId: sessionId)
        }
    }

    /// The delegate agents Hermes still has for one live session
    /// (`subagent.list`), each as the card a `subagent.*` frame would have
    /// made: a chat opened or reconnected while they run never saw those.
    func subagentRoster(sessionId: String) async throws -> [DelegateAgentActivity] {
        let result = try await rpc("subagent.list", params: ["session_id": sessionId])
        guard let rows = result.objectValue?["subagents"]?.arrayValue else {
            throw HermesError.invalidResponse
        }
        let agents = rows.compactMap { DelegateAgentActivity(rosterRow: $0.objectValue, sessionId: sessionId) }
        // A row without an id could be any running agent: trust none of it.
        guard agents.count == rows.count else { throw HermesError.invalidResponse }
        return agents
    }

    /// Queues `text` into one running delegate agent (`subagent.steer`).
    /// Hermes hands it over at the agent's next tool step; false when Hermes
    /// rejected it because the agent isn't running for this session.
    func steerSubagent(sessionId: String, subagentId: String, text: String) async throws -> Bool {
        let result = try await rpc("subagent.steer", params: [
            "session_id": sessionId,
            "subagent_id": subagentId,
            "text": text
        ])
        switch result.objectValue?["status"]?.stringValue {
        case "queued": return true
        case "rejected": return false
        // Only an explicit rejection may end the card.
        default: throw HermesError.invalidResponse
        }
    }

    /// Stops one running delegate agent (`subagent.interrupt`). False when
    /// Hermes no longer has that agent running for this session.
    func interruptSubagent(sessionId: String, subagentId: String) async throws -> Bool {
        let result = try await rpc("subagent.interrupt", params: [
            "session_id": sessionId,
            "subagent_id": subagentId
        ])
        // A reply without `found` must not end a card that may still run.
        guard let found = result.objectValue?["found"]?.boolValue else { throw HermesError.invalidResponse }
        return found
    }

    /// The end of one delegate agent's live transcript (`subagent.tail`,
    /// at most 16 KB).
    func tailSubagent(sessionId: String, subagentId: String) async throws -> SubagentTail {
        let result = try await rpc("subagent.tail", params: [
            "session_id": sessionId,
            "subagent_id": subagentId
        ])
        guard let object = result.objectValue else { throw HermesError.invalidResponse }
        return SubagentTail(
            available: object["available"]?.boolValue ?? false,
            text: object["text"]?.stringValue ?? "",
            truncated: object["truncated"]?.boolValue ?? false
        )
    }

    /// The newest rows of one delegate agent's own stored transcript
    /// (`session.transcript` with `subagent_id`), as plain text, for when
    /// `subagent.tail` has nothing. Hermes answers the tail only for the
    /// exact session that spawned the agent, while `subagent.list` (and so
    /// the cards) also names agents the chat reached through a resume, a
    /// compression or another device: this read takes the roster's rule
    /// (issue 4360).
    func subagentTranscriptTail(sessionId: String, subagentId: String) async throws -> SubagentTail {
        let result = try await rpc("session.transcript", params: [
            "session_id": sessionId,
            "subagent_id": subagentId,
            "order": "latest",
            "limit": 40
        ])
        guard let object = result.objectValue else { throw HermesError.invalidResponse }
        let rows = (object["rows"]?.arrayValue ?? []).compactMap(\.objectValue)
        // Latest order: a null cursor means these rows reach the first one.
        let older = object["next_cursor"]?.stringValue != nil
        let text = SubagentTail.text(fromTranscriptRows: rows, startsAtGoal: !older)
        return SubagentTail(available: (object["available"]?.boolValue ?? false) && !text.isEmpty, text: text, truncated: older,
                            entries: SubagentTail.entries(fromTranscriptRows: rows, startsAtGoal: !older),
                            childSessionID: object["child_session_id"]?.stringValue)
    }

    /// Whether Hermes is holding new delegate agents (`delegation.status`).
    /// The pause covers the whole Hermes, not one profile.
    func delegationPaused() async throws -> Bool {
        let result = try await rpc("delegation.status")
        guard let paused = result.objectValue?["paused"]?.boolValue else { throw HermesError.invalidResponse }
        return paused
    }

    /// Holds or releases new delegate agents (`delegation.pause`); agents
    /// already running keep going. Returns the state Hermes reports.
    func setDelegationPaused(_ paused: Bool) async throws -> Bool {
        let result = try await rpc("delegation.pause", params: ["paused": paused])
        guard let state = result.objectValue?["paused"]?.boolValue else { throw HermesError.invalidResponse }
        return state
    }

    // MARK: Credential vault

    /// The profile's saved logins, cards and addresses (`vault.list`):
    /// Hermes' own vault and every unlocked password manager. Metadata
    /// only; Hermes never sends a password, card number or address back.
    func vaultItems() async throws -> [VaultItem] {
        let result = try await rpc("vault.list", timeout: 45)
        guard let rows = result.objectValue?["items"]?.arrayValue else { throw HermesError.invalidResponse }
        return rows.compactMap { $0.objectValue.flatMap(VaultItem.init(object:)) }
    }

    /// Where Hermes may take logins from (`vault.sources`): its own vault,
    /// then each password manager it supports.
    func vaultSources() async throws -> [VaultSource] {
        let result = try await rpc("vault.sources")
        guard let rows = result.objectValue?["sources"]?.arrayValue else { throw HermesError.invalidResponse }
        return rows.compactMap { $0.objectValue.flatMap(VaultSource.init(object:)) }
    }

    /// Turns a password manager on or off as a login source
    /// (`vault.source.set`); turning it off also locks it.
    func setVaultSource(_ name: String, enabled: Bool) async throws {
        _ = try await rpc("vault.source.set", params: ["name": name, "enabled": enabled])
    }

    /// Unlocks a password manager for Hermes with its master password
    /// (`vault.unlock`). The password goes once onto the socket: Hermes
    /// hands it to the manager's own tool and keeps only its session.
    func unlockVaultSource(_ name: String, password: String) async throws {
        _ = try await rpc("vault.unlock", params: ["name": name, "password": password], timeout: 60)
    }

    /// Makes Hermes forget a password manager's unlocked session
    /// (`vault.lock`).
    func lockVaultSource(_ name: String) async throws {
        _ = try await rpc("vault.lock", params: ["name": name])
    }

    /// Saves a login, card or address in Hermes' own vault (`vault.add`).
    /// `secret` goes once onto the socket into Hermes' encrypted store;
    /// the answer is the new item's id.
    func addVaultItem(kind: String, label: String, origin: String?, secret: [String: String]) async throws -> String {
        var params: [String: Any] = ["kind": kind, "label": label, "secret": secret]
        if let origin { params["origin"] = origin }
        let result = try await rpc("vault.add", params: params)
        guard let id = result.objectValue?["id"]?.stringValue else { throw HermesError.invalidResponse }
        return id
    }

    /// Changes an item in Hermes' own vault (`vault.update`). A field
    /// `secret` leaves out keeps its saved value; no origin removes the
    /// site. With the `revision` it was listed at, Hermes turns down an
    /// edit over a change made since.
    func updateVaultItem(id: String, revision: Int?, label: String, origin: String?, secret: [String: String]) async throws {
        var params: [String: Any] = ["id": id, "label": label, "origin": origin ?? "", "secret": secret]
        if let revision { params["expected_revision"] = revision }
        _ = try await rpc("vault.update", params: params)
    }

    /// Deletes an item from Hermes' own vault (`vault.remove`); false when
    /// it was already gone.
    func removeVaultItem(id: String) async throws -> Bool {
        let result = try await rpc("vault.remove", params: ["id": id])
        guard let removed = result.objectValue?["removed"]?.boolValue else { throw HermesError.invalidResponse }
        return removed
    }

    // MARK: Plugins

    /// One of Hermes' plugin actions (`plugins.manage`: list, install,
    /// toggle, update, remove) for `profile`, its own plugins folder and
    /// switches. Hermes' dashboard routes for plugins act on the dashboard's
    /// own (default) profile whatever profile asks, so every bot's changes
    /// go here (Eric, 2026-12-12). An install or update clones and scans a
    /// repository: it gets the three minutes its dashboard route had.
    func managePlugins(action: String, profile: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        var params = params
        params["action"] = action
        params["profile"] = profile
        let timeout: TimeInterval = action == "install" || action == "update" ? 180 : action == "check" ? 120 : action == "list" ? Self.requestTimeout : 60
        let result = try await rpc("plugins.manage", params: params, timeout: timeout)
        guard let object = result.anyValue as? [String: Any] else { throw HermesError.invalidResponse }
        return object
    }

    // MARK: Plugin settings

    /// A plugin's own settings fields with their current values
    /// (`plugins.manage` `list`, the plugin's `settings_schema`). Nil when
    /// Hermes doesn't list the plugin.
    /// The key is the one Hermes writes the plugin's settings under.
    func pluginSettingFields(plugin name: String, profile: String) async throws -> (key: String, fields: [PluginSettingField])? {
        let result = try await rpc("plugins.manage", params: ["action": "list", "profile": profile])
        guard let object = result.anyValue as? [String: Any] else { throw HermesError.invalidResponse }
        guard let row = PluginSettings.row(named: name, in: object) else { return nil }
        return (PluginSettings.text(row["key"]) ?? name, PluginSettings.fields(from: row))
    }

    /// Writes a plugin's settings values (`plugins.manage` `settings`) and
    /// answers its fields as Hermes now has them.
    func savePluginSettings(key name: String, values: [String: Any], profile: String) async throws -> [PluginSettingField]? {
        let result = try await rpc("plugins.manage", params: ["action": "settings", "key": name, "values": values, "profile": profile])
        guard let object = result.anyValue as? [String: Any] else { throw HermesError.invalidResponse }
        guard object["ok"] as? Bool == true else {
            // Hermes' own reason for refusing a value, when it gives one.
            if let reason = PluginSettings.text(object["error"]) { throw PluginSettings.FieldError(message: reason) }
            throw HermesError.invalidResponse
        }
        return (object["plugin"] as? [String: Any]).map(PluginSettings.fields(from:))
    }

    // MARK: Hosted apps

    /// The account owner the Connectors page's calls name: the profile's
    /// own Nous account, not a chat's.
    private static let hostedAppsOwner: [String: Any] = ["type": "account"]
    /// A sign-in start can wait up to 31 s for the Portal's page.
    static let hostedAppsTimeout: TimeInterval = 45

    /// Whether hosted apps are on for this Hermes, and each app's
    /// connection on the profile (`connectors.list`).
    func hostedAppStatuses() async throws -> (available: Bool, statuses: [HostedAppStatus]) {
        let result = try await rpc("connectors.list", params: ["owner": Self.hostedAppsOwner], timeout: Self.hostedAppsTimeout)
        guard let object = result.objectValue else { throw HermesError.invalidResponse }
        let rows = object["connectors"]?.arrayValue ?? []
        return (object["available"]?.boolValue ?? false, rows.compactMap { $0.objectValue.flatMap(HostedAppStatus.init(object:)) })
    }

    /// The apps Hermes can connect (`connectors.catalog`).
    func hostedAppCatalog() async throws -> [HostedAppCatalogEntry] {
        let result = try await rpc("connectors.catalog", timeout: Self.hostedAppsTimeout)
        guard let rows = result.objectValue?["connectors"]?.arrayValue else { throw HermesError.invalidResponse }
        return rows.compactMap { $0.objectValue.flatMap(HostedAppCatalogEntry.init(object:)) }
    }

    /// The profile's signed-in app accounts (`connectors.accounts`).
    func hostedAppAccounts() async throws -> [HostedAppAccount] {
        let result = try await rpc("connectors.accounts", timeout: Self.hostedAppsTimeout)
        guard let rows = result.objectValue?["accounts"]?.arrayValue else { throw HermesError.invalidResponse }
        return rows.compactMap { $0.objectValue.flatMap(HostedAppAccount.init(object:)) }
    }

    /// The rules over which apps and tools Hermes may use
    /// (`connectors.policy.get`).
    func hostedAppPolicy() async throws -> HostedAppPolicy {
        let result = try await rpc("connectors.policy.get", timeout: Self.hostedAppsTimeout)
        guard let object = result.objectValue, let policy = HostedAppPolicy(object: object) else { throw HermesError.invalidResponse }
        return policy
    }

    /// Turns an app on or off, or sets which of its tools are off
    /// (`connectors.policy.set`), against the member rules' revision.
    /// Returns the new revision.
    func setHostedAppPolicy(change: [String: Any], expectedRevision: String) async throws -> String {
        let result = try await rpc("connectors.policy.set", params: ["change": change, "expected_revision": expectedRevision], timeout: Self.hostedAppsTimeout)
        guard let revision = result.objectValue?["revision"]?.stringValue else { throw HermesError.invalidResponse }
        return revision
    }

    /// An app's tools (`connectors.tools`), from Hermes' cache unless
    /// `refresh`.
    func hostedAppTools(_ slug: String, refresh: Bool = false) async throws -> [HostedAppTool] {
        let result = try await rpc("connectors.tools", params: ["slug": slug, "refresh": refresh], timeout: Self.hostedAppsTimeout)
        guard let rows = result.objectValue?["tools"]?.arrayValue else { throw HermesError.invalidResponse }
        return rows.compactMap { $0.objectValue.flatMap(HostedAppTool.init(object:)) }
    }

    /// Starts connecting an app (`connectors.connect`): a new account
    /// (named with `alias`, or by the vendor), or with `repairing` that
    /// account signed in again. The answer carries the page to open.
    func connectHostedApp(_ slug: String, alias: String? = nil, repairing connectionID: String? = nil) async throws -> HostedAppOperation {
        var params: [String: Any] = ["owner": Self.hostedAppsOwner, "connectors": [slug], "reconnect": connectionID != nil]
        if let connectionID {
            params["connection_id"] = connectionID
        } else if let alias {
            params["alias"] = alias
        }
        let result = try await rpc("connectors.connect", params: params, timeout: Self.hostedAppsTimeout)
        guard let object = result.objectValue, let operation = HostedAppOperation(object: object) else { throw HermesError.invalidResponse }
        return operation
    }

    /// How far an app's sign-in got (`connectors.operation.status`).
    func hostedAppOperation(_ id: String) async throws -> HostedAppOperation {
        let result = try await rpc("connectors.operation.status", params: ["owner": Self.hostedAppsOwner, "op_id": id])
        guard let object = result.objectValue, let operation = HostedAppOperation(object: object) else { throw HermesError.invalidResponse }
        return operation
    }

    /// The browser came back: Hermes reads the accounts now rather than at
    /// its next tick (`connectors.operation.wake`).
    func wakeHostedAppOperation(_ id: String) async throws {
        _ = try await rpc("connectors.operation.wake", params: ["owner": Self.hostedAppsOwner, "op_id": id])
    }

    /// Stops waiting on a sign-in (`connection.respond`, Continue).
    func settleHostedAppOperation(_ id: String) async throws {
        _ = try await rpc("connection.respond", params: ["owner": Self.hostedAppsOwner, "op_id": id, "result": ["targets": [Any](), "settled_by": "continue"]])
    }

    /// Names an account (`connectors.accounts.rename`); Hermes' copy back.
    func renameHostedAppAccount(_ connectionID: String, to alias: String) async throws -> HostedAppAccount {
        let result = try await rpc("connectors.accounts.rename", params: ["connection_id": connectionID, "alias": alias], timeout: Self.hostedAppsTimeout)
        guard let object = result.objectValue, let account = HostedAppAccount(object: object) else { throw HermesError.invalidResponse }
        return account
    }

    /// Disconnects an account (`connectors.accounts.remove`).
    func removeHostedAppAccount(_ connectionID: String) async throws {
        _ = try await rpc("connectors.accounts.remove", params: ["connection_id": connectionID], timeout: Self.hostedAppsTimeout)
    }

    // MARK: Connect cards

    /// A chat's connect card names its session as the owner.
    private static func connectionOwner(_ sessionId: String) -> [String: Any] {
        ["type": "session", "session_id": sessionId]
    }

    /// The connect card's answer (`connection.respond`): rows approved
    /// (with the keys typed for them) or skipped, or Continue. Hermes
    /// answers with the next `connection.update`.
    func respondToConnection(opID: String, sessionId: String, targets: [[String: Any]] = [], continues: Bool = false) async throws {
        var result: [String: Any] = ["targets": targets]
        if continues { result["settled_by"] = "continue" }
        _ = try await rpc("connection.respond", params: [
            "owner": Self.connectionOwner(sessionId), "op_id": opID, "result": result
        ], timeout: Self.hostedAppsTimeout)
    }

    /// Try Again on an app whose sign-in page went dead: Hermes mints a
    /// new one on the open operation (`connectors.connect`, `reconnect`).
    func reissueConnection(sessionId: String, name: String) async throws {
        _ = try await rpc("connectors.connect", params: [
            "owner": Self.connectionOwner(sessionId), "connectors": [name], "reconnect": true
        ], timeout: Self.hostedAppsTimeout)
    }

    /// The sign-in page closed: Hermes reads the account now rather than
    /// at its next tick (`connectors.operation.wake`).
    func wakeConnection(opID: String, sessionId: String) async throws {
        _ = try await rpc("connectors.operation.wake", params: ["owner": Self.connectionOwner(sessionId), "op_id": opID])
    }

    /// Hermes' models (`model.options`), for the model pickers, as the
    /// answer came, which they keep (AppState.modelProviders(in:) reads it).
    /// Its rows also carry each signed-in provider's subscription windows
    /// and rate limit from Hermes' cache, Settings > Usage's quota (#813),
    /// and asking starts Hermes' background refresh of that cache. The model
    /// sheet names its chat's session.
    /// With `refresh`, Hermes drops its cached provider model lists and
    /// fetches every provider's live list before it answers (Refresh models,
    /// issue 1807), which can take a while; a Hermes that doesn't know the
    /// flag answers from its cache.
    func modelOptionsAnswer(sessionId: String? = nil, refresh: Bool = false) async throws -> [String: Any] {
        var params: [String: Any] = ["explicit_only": true]
        if let sessionId { params["session_id"] = sessionId }
        let result: AnyCodable
        if refresh {
            do {
                result = try await rpc(
                    "model.options",
                    params: params.merging(["refresh": true]) { $1 },
                    timeout: Self.modelRefreshTimeout
                )
            } catch let error as RpcError where error.refusesUnknownParam("refresh") {
                result = try await rpc("model.options", params: params)
            }
        } else {
            result = try await rpc("model.options", params: params)
        }
        // Anything but an answer is a failed read, never one with no models.
        guard let answer = result.anyValue as? [String: Any] else { throw HermesError.invalidResponse }
        return answer
    }

    /// The gateway can answer without switching: a guarded pick (expensive
    /// model, data-training tier, or a switch that abandons a large cached
    /// context) comes back as `confirm_required` and nothing is applied until
    /// the client repeats the call with `confirm_expensive_model`.
    func setModel(_ sessionId: String, model: String, provider: String, confirmed: Bool = false) async throws -> ModelSwitchOutcome {
        if speaksSessionAuthority {
            return try await authorityModelPick(sessionId, model: model, provider: provider, confirmed: confirmed)
        }
        var params: [String: Any] = [
            "key": "model",
            "session_id": sessionId,
            "value": "\(model) --provider \(provider) --session"
        ]
        if confirmed { params["confirm_expensive_model"] = true }
        let result: AnyCodable
        do {
            result = try await rpc("config.set", params: params)
        } catch let error as RpcError where speaksSessionAuthority
                    && (error.refusesShape || error.reason == "use_session_mutation_model") {
            // The authority refuses a model `config.set` by name: a pick is
            // a mutation there. Any other refusal stands.
            return try await authorityModelPick(sessionId, model: model, provider: provider, confirmed: confirmed)
        }
        return ModelSwitchOutcome(from: result, requestedModel: model)
    }

    /// The authority's model pick (`config.set model` is refused there:
    /// `use_session_mutation_model`). A model it flags answers with a
    /// `confirm` token instead of switching; the confirmed pick sends that
    /// token back, and only that exact token applies it.
    private func authorityModelPick(
        _ sessionId: String,
        model: String,
        provider: String,
        confirmed: Bool
    ) async throws -> ModelSwitchOutcome {
        var payload: [String: Any] = ["model": model, "provider": provider]
        let key = "\(sessionId)\n\(model)\n\(provider)"
        if confirmed, let token = modelConfirmTokens[key] { payload["confirm"] = token }
        let result = try await authorityMutation(
            sessionId: sessionId, operation: "model", payload: payload, fencesGeneration: true
        )
        let object = result.objectValue ?? [:]
        let confirmRequired = object["confirm_required"]?.boolValue == true
        if confirmRequired, let token = object["confirm"]?.stringValue {
            modelConfirmTokens[key] = token
        } else {
            modelConfirmTokens.removeValue(forKey: key)
        }
        return ModelSwitchOutcome(
            // A pick waiting on confirmation names its resolved target as
            // `target_model`, and has no `model` until it applies.
            model: object["model"]?.stringValue ?? object["target_model"]?.stringValue ?? model,
            confirmRequired: confirmRequired,
            confirmMessage: object["confirm_message"]?.stringValue ?? "",
            deferred: object["deferred"]?.boolValue ?? false
        )
    }

    /// The authority's `confirm` token per session, model and provider.
    private var modelConfirmTokens: [String: String] = [:]

    func setReasoning(_ sessionId: String, effort: String) async throws {
        _ = try await rpc("config.set", params: [
            "key": "reasoning",
            "session_id": sessionId,
            "value": effort
        ])
    }

    /// Session-scoped `/fast`. A gateway older than Ultrafast refuses
    /// "ultrafast" as an unknown word.
    func setSpeed(_ sessionId: String, speed: ModelSpeed) async throws {
        _ = try await rpc("config.set", params: [
            "key": "fast",
            "session_id": sessionId,
            "value": speed.rawValue
        ])
    }

    /// Session-only approval bypass, matching Desktop and the TUI's Shift+Tab.
    /// The persistent profile default is managed separately through Settings.
    func setSessionYolo(_ sessionId: String, enabled: Bool) async throws {
        _ = try await rpc("config.set", params: [
            "key": "yolo",
            "session_id": sessionId,
            "value": enabled ? "1" : "0"
        ])
    }

    /// Hermes' profile-wide approval mode (`approvals.mode`: manual, smart
    /// or off), written for the profile the chat runs under. Returns the
    /// mode Hermes says is in force, when it names one.
    func setApprovalMode(_ sessionId: String, mode: String) async throws -> String? {
        // Saved in the profile config, so it queues with the other saves: a
        // save between its read and its write would put the old mode back.
        let result = try await ProfileConfigWriteQueue.runThrowing { [self] in
            try await rpc("config.set", params: [
                "key": "approvals.mode",
                "session_id": sessionId,
                "value": mode
            ])
        }
        return result.objectValue?["value"]?.stringValue?.lowercased()
    }

    /// The approval mode in force for the chat's profile (`config.get
    /// approvals.mode`), for a write whose answer was lost.
    func approvalMode(_ sessionId: String) async throws -> String? {
        let result = try await rpc("config.get", params: [
            "key": "approvals.mode",
            "session_id": sessionId
        ])
        return result.objectValue?["value"]?.stringValue?.lowercased()
    }

    func contextBreakdown(_ sessionId: String) async throws -> ContextBreakdown {
        let result = try await rpc("session.context_breakdown", params: [
            "session_id": sessionId
        ])
        return ContextBreakdown(from: result)
    }

    // MARK: - Slash Commands

    /// The commands a chat takes. `profile` names the profile that owns the
    /// chat (a Bot Chat's bot): a gateway serving several profiles on one
    /// socket finds another profile's chat only by it, and answers
    /// `not_found` without it (issue 4808). Unnamed, `scopeParams` names the
    /// one the chat was opened under, else the client's own.
    func commandsCatalog(sessionId: String? = nil, profile: String? = nil) async throws -> AnyCodable {
        var params: [String: Any] = [:]
        if let sessionId { params["session_id"] = sessionId }
        if let profile = profile?.trimmingCharacters(in: .whitespacesAndNewlines), !profile.isEmpty {
            params["profile"] = profile
        }
        return try await rpc("commands.catalog", params: params.isEmpty ? nil : params)
    }

    func executeSlash(sessionId: String, command: String) async throws -> AnyCodable {
        // Strip leading slashes so callers can pass "/clear" or "clear"
        let cleaned = command.replacingOccurrences(of: "^/+", with: "", options: .regularExpression)
        return try await rpc("slash.exec", params: [
            "session_id": sessionId,
            "command": cleaned
        ])
    }

    /// `/reload-mcp` (`reload.mcp`), which `slash.exec` refuses: Hermes
    /// brings the profile's MCP servers in step with its config. Without
    /// `confirm` it may only ask (`confirm_required`, with what to send).
    /// `always` also turns off approvals.mcp_reload_confirm.
    /// Neither `hermes dashboard`'s contract nor the session authority's
    /// (Hermes 1.0.x) has `profile` for `reload.mcp`, and both refuse it
    /// ("profile: Extra inputs are not permitted", desktop issue 987,
    /// issue 4894): the call goes unscoped, and Hermes reloads the profile
    /// of the chat `session_id` names. An authority before Hermes 1.0.4
    /// refuses `always` too, so the call goes again without it there.
    func reloadMCP(sessionId: String, confirm: Bool, always: Bool) async throws -> MCPReloadOutcome {
        var params: [String: Any] = ["session_id": sessionId]
        if confirm { params["confirm"] = true }
        if always { params["always"] = true }
        do {
            let result = try await rpc("reload.mcp", params: params, timeout: Self.mcpReloadTimeout, scoped: false)
            return MCPReloadOutcome(from: result)
        } catch let error as RpcError where always && speaksSessionAuthority
            // The refusal names always, or is the authority's contract check with no key named (before
            // Hermes 1.0.4); a 4000 names its key, so one naming another stands (issue 4927).
            && (error.refusesUnknownParam("always") || (error.code == 4001 && error.reason == "invalid_params"
                && (error.fields?.isEmpty ?? true))) {
            params.removeValue(forKey: "always")
            let result = try await rpc("reload.mcp", params: params, timeout: Self.mcpReloadTimeout, scoped: false)
            return MCPReloadOutcome(from: result)
        }
    }

    /// `/reload-skills` (`skills.reload`), which `slash.exec` refuses:
    /// Hermes rescans the profile's skills and says what changed.
    func reloadSkills(sessionId: String) async throws -> String {
        let result = try await rpc("skills.reload", params: ["session_id": sessionId])
        return result.objectValue?["output"]?.stringValue ?? ""
    }

    /// Starts a side agent (`prompt.background` / `prompt.btw`) and
    /// returns its task id.
    func startSideAgent(_ kind: SideAgentKind, sessionId: String, text: String) async throws -> String? {
        let result = try await rpc(kind.method, params: [
            "session_id": sessionId,
            "text": text
        ])
        return result.objectValue?["task_id"]?.stringValue
    }

    /// The background processes this chat started (Hermes' `/stop`).
    /// Returns how many stopped.
    func stopProcesses(sessionId: String) async throws -> Int {
        let result = try await rpc("process.stop", params: ["session_id": sessionId])
        return result.objectValue?["killed"]?.intValue ?? 0
    }

    /// What `/undo` and `/retry` rewind from: the session's user turns and
    /// the fences a rewind must present, read from one `session.resume`
    /// like Hermes' own clients do. `profile` opens a bot chat's store, as
    /// for any resume.
    func rewindSnapshot(sessionId: String, profile: String? = nil) async throws -> SessionRewindSnapshot {
        let object = try await resumeSessionObject(sessionId, omitMessages: false, profile: profile)
        return SessionRewindSnapshot(resume: object)
    }

    /// Hermes' `session.mutate` rewind: archives the user turn
    /// `targetMessageID` and everything after it. The gateway refuses a
    /// running session (`session_busy`) and a moved one
    /// (`revision_conflict`, `stale_generation`).
    func rewindSession(
        sessionId: String,
        targetMessageID: Int,
        snapshot: SessionRewindSnapshot,
        profile: String? = nil
    ) async throws -> SessionRewindReceipt {
        if !speaksSessionAuthority {
            return try await undoTurns(sessionId: sessionId, targetMessageID: targetMessageID, snapshot: snapshot)
        }
        var params: [String: Any] = [
            "session_id": sessionId,
            "request_id": UUID().uuidString.lowercased(),
            "operation": "rewind",
            "payload": ["target_message_id": targetMessageID]
        ]
        if let revision = snapshot.revision { params["expected_revision"] = revision }
        if let generation = snapshot.generation { params["expected_generation"] = generation }
        if let profile, !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            params["profile"] = profile
        }
        let result = try await rpc("session.mutate", params: params)
        // The authority's rewind moves both fences, which the next steer,
        // answer or mutation names.
        noteAuthorityFences(
            sessionId: sessionId,
            generation: Self.exactIntValue(result.objectValue?["execution_generation"]),
            revision: Self.exactIntValue(result.objectValue?["revision"])
        )
        return SessionRewindReceipt(result: result)
    }

    /// `hermes dashboard`'s rewind: it has no `session.mutate`, so its own
    /// `/undo N` takes back the target turn and every turn after it, N
    /// counted in the snapshot just read, on the runtime that resume
    /// answered with. Its answer puts the target's words back (`prefill`).
    private func undoTurns(
        sessionId: String,
        targetMessageID: Int,
        snapshot: SessionRewindSnapshot
    ) async throws -> SessionRewindReceipt {
        guard let index = snapshot.turns.firstIndex(where: { $0.rowID == targetMessageID }) else {
            return SessionRewindReceipt(rewoundCount: 0, text: nil)
        }
        let result = try await executeSlash(
            sessionId: snapshot.runtimeSessionID ?? sessionId,
            command: "undo \(snapshot.turns.count - index)"
        )
        return SessionRewindReceipt(undoPrefill: result)
    }

    /// Hermes' file checkpoints for the chat's working folder (`/rollback`):
    /// `rollback.list`, `rollback.diff` or `rollback.restore` with
    /// `params`, which `slash.exec` refuses for a chat like Conduit's.
    /// `profile` opens a bot chat's store, as for a rewind.
    func rollback(_ method: RollbackMethod, sessionId: String, params: [String: Any], profile: String? = nil) async throws -> AnyCodable {
        var params = params
        params["session_id"] = sessionId
        if let profile, !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            params["profile"] = profile
        }
        return try await rpc(method.rawValue, params: params)
    }

    /// The chat's goal, loop and heartbeat (`session.control.read`).
    func sessionControl(sessionId: String, profile: String? = nil) async throws -> SessionControlSnapshot {
        var params: [String: Any] = ["session_id": sessionId]
        if let profile, !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { params["profile"] = profile }
        guard let snapshot = SessionControlSnapshot(try await rpc("session.control.read", params: params)) else {
            throw HermesError.invalidResponse
        }
        return snapshot
    }

    /// Runs one control action (`session.control`) and returns what the
    /// chat's controls are now, with Hermes' own words when it gave any.
    func runSessionControl(_ action: SessionControlAction, sessionId: String, profile: String? = nil) async throws -> (snapshot: SessionControlSnapshot?, note: String?) {
        var params: [String: Any] = ["session_id": sessionId, "action": action.name]
        if let args = action.args { params["args"] = args }
        if let profile, !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { params["profile"] = profile }
        let result = try await rpc("session.control", params: params)
        let dispatch = result.objectValue?["dispatch"]?.objectValue
        let note = ["output", "notice", "message"].lazy
            .compactMap { dispatch?[$0]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        return (SessionControlSnapshot(result), note)
    }

    /// The background processes a live session started (`process.list`):
    /// servers, watchers and long builds Hermes left running.
    func backgroundProcesses(sessionId: String, profile: String? = nil) async throws -> [BackgroundProcess] {
        var params: [String: Any] = ["session_id": sessionId]
        if let profile, !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { params["profile"] = profile }
        let result = try await rpc("process.list", params: params)
        guard let rows = result.objectValue?["processes"]?.arrayValue else { throw HermesError.invalidResponse }
        return rows.compactMap { BackgroundProcess($0.objectValue) }
    }

    /// Ends one background process (`process.kill`).
    func killBackgroundProcess(sessionId: String, processId: String, profile: String? = nil) async throws {
        var params: [String: Any] = ["session_id": sessionId, "process_id": processId]
        if let profile, !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { params["profile"] = profile }
        _ = try await rpc("process.kill", params: params)
    }

    func dispatchCommand(sessionId: String, name: String, arg: String) async throws -> AnyCodable {
        return try await rpc("command.dispatch", params: [
            "session_id": sessionId,
            "name": name,
            "arg": arg
        ])
    }

    /// Dedicated manual-compression RPC (`session.compress`) — the same path
    /// the TUI and Hermes Desktop use for `/compress`. It must NOT go through
    /// `slash.exec`: compressing a large session legitimately outlives the
    /// generic request timeout, which surfaces as a failure while the gateway
    /// is still compressing (upstream #44456). `focusTopic` mirrors Desktop: it is
    /// omitted entirely when empty rather than sent as an empty string.
    func compressSession(
        sessionId: String,
        focusTopic: String? = nil,
        timeout: TimeInterval = sessionCompressTimeout
    ) async throws -> SessionCompressResult {
        var params: [String: Any] = ["session_id": sessionId]
        let trimmedTopic = focusTopic?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedTopic, !trimmedTopic.isEmpty {
            params["focus_topic"] = trimmedTopic
        }
        // The authority has no `session.compress`: a compression is a
        // mutation, with the topic as `focus`.
        if !speaksSessionAuthority {
            do {
                let result = try await rpc("session.compress", params: params, timeout: timeout)
                return SessionCompressResult(from: result)
            } catch let error as RpcError where speaksSessionAuthority && error.refusesShape {}
        }
        var payload: [String: Any] = [:]
        if let trimmedTopic, !trimmedTopic.isEmpty { payload["focus"] = trimmedTopic }
        let result = try await authorityMutation(
            sessionId: sessionId, operation: "compress", payload: payload, fencesGeneration: true, timeout: timeout
        )
        return SessionCompressResult(from: result)
    }

    /// Whether `error` means "this gateway predates the RPC method". Upstream
    /// answers unknown methods with the JSON-RPC `-32601` "unknown method"
    /// error (`tui_gateway/server.py`), and Hermes Desktop treats the same
    /// message family (`method not found` / `-32601` / `unknown method` /
    /// `no such method`, `apps/desktop/src/lib/gateway-rpc.ts`) as the
    /// legacy-gateway signal. Timeouts, busy rejections, connection failures,
    /// and compression errors are deliberately NOT in this class — a slow RPC
    /// must never be retried as a missing one.
    static func isMissingRPCMethod(_ error: Error) -> Bool {
        let message: String
        if let rpcError = error as? RpcError {
            if rpcError.code == -32601 { return true }
            message = rpcError.message
        } else {
            message = (error as? LocalizedError)?.errorDescription
                ?? String(describing: error)
        }
        return matchesMissingMethodPattern(message)
    }

    private static func matchesMissingMethodPattern(_ message: String) -> Bool {
        // Plain substring checks over Desktop's regex — the pattern is a
        // compile-constant, so NSRegularExpression buys nothing here.
        let lowered = message.lowercased()
        return lowered.contains("method not found")
            || lowered.contains("-32601")
            || lowered.contains("unknown method")
            || lowered.contains("no such method")
    }

    /// Whether `session.resume` refused to carry the whole transcript: past
    /// `sessions.max_resume_messages` (default 20,000) Hermes answers 4130
    /// "This session is too long to reload safely" (`_resume_guard` in
    /// `tui_gateway/methods_session.py`). Its compact resume
    /// (`omit_messages`) counts only the newest segment and still opens the
    /// chat (issue 2025).
    nonisolated static func isResumeTooLongError(_ error: RpcError) -> Bool {
        error.code == 4130
    }

    /// Whether `error` means "the runtime session id is gone" — the gateway
    /// answers session-scoped RPCs for a reaped/detached runtime with
    /// `_err(4001, "session not found")` (`tui_gateway/server.py::_sess_nowait`),
    /// and the client is expected to recover by resuming the STORED session
    /// id. Hermes Desktop classifies the same condition by the
    /// `/session not found/i` message. Timeouts, busy rejections, connection
    /// loss, and compression failures are never in this class. The session
    /// authority answers its refusals with 4001 too, each naming its
    /// `data.reason`: only `not_found` means the session is gone, so an
    /// `invalid_params` or `permission_denied` shows as the refusal it is.
    static func isSessionNotFoundError(_ error: Error) -> Bool {
        if let rpcError = error as? RpcError {
            if rpcError.code == 4001, rpcError.reason == nil || rpcError.reason == "not_found" { return true }
            return rpcError.message.lowercased().contains("session not found")
        }
        let message = (error as? LocalizedError)?.errorDescription
            ?? String(describing: error)
        return message.lowercased().contains("session not found")
    }

    /// Whether `session.resume` says Hermes has no chat under that id and
    /// profile: 4007 from the dashboard's gateway, `not_found` from the
    /// session authority (issue 5227, which only 4007 counted before). A
    /// 4001 with no reason isn't one: a resume doesn't answer it.
    nonisolated static func isResumeNotFoundError(_ error: Error) -> Bool {
        guard let refusal = error as? RpcError else { return false }
        return refusal.code == 4007 || isAuthorityNotFound(refusal)
    }

    nonisolated static func isAuthorityNotFound(_ error: Error) -> Bool {
        (error as? RpcError)?.reason == "not_found"
    }

    /// Whether `error` means the hosted room is gone/tombstoned: `groups.*`
    /// answers the room-error envelope (4112 "room not found" / 4114) unless
    /// the caller opted into disbanded rooms. The room's driver keeps
    /// running server-side; a client surface showing the room must close.
    static func isRoomNotFoundError(_ error: Error) -> Bool {
        if let rpcError = error as? RpcError {
            if rpcError.code == 4112 || rpcError.code == 4114 { return true }
            return rpcError.message.lowercased().contains("hosted room not found")
        }
        let message = (error as? LocalizedError)?.errorDescription
            ?? String(describing: error)
        return message.lowercased().contains("hosted room not found")
    }

    // MARK: - Attachments

    func attachImage(_ sessionId: String, base64: String, filename: String, media: PromptMedia? = nil) async throws -> String? {
        try media?.verify(self, session: sessionId)
        let result = try await rpc("image.attach_bytes", params: [
            "session_id": sessionId,
            "content_base64": base64,
            "filename": filename
        ], timeout: Self.uploadTimeout(forPayloadCharacters: base64.utf8.count))
        let path = result.objectValue?["path"]?.stringValue
        // The dashboard holds a staged image for the chat's next prompt; the
        // authority only stages it, and the prompt names it.
        if speaksSessionAuthority, let path, !path.isEmpty,
           let mime = result.objectValue?["mime"]?.stringValue, !mime.isEmpty {
            try media?.append(path: path, mime: mime, client: self, session: sessionId)
        }
        return path
    }

    /// Stages an audio file or video for the chat's next prompt
    /// (`media.attach_bytes`, Hermes 1.0.4+), as Hermes Desktop sends one:
    /// Hermes hands it to a model that takes audio or video natively (GPT-6.3
    /// Astra) as the clip itself, and to any other as a note naming its path.
    /// Held for the next prompt like a picture, and on the authority named in
    /// its `attachments`, so `detachImage` takes it back. Returns the staged
    /// path. A Hermes without the method throws -32601
    /// (`isNativeClipRefusal`), and the clip goes as a file instead.
    func attachMedia(_ sessionId: String, base64: String, filename: String, media: PromptMedia? = nil) async throws -> String? {
        try media?.verify(self, session: sessionId)
        let result = try await rpc("media.attach_bytes", params: [
            "session_id": sessionId,
            "content_base64": base64,
            "filename": filename
        ], timeout: Self.uploadTimeout(forPayloadCharacters: base64.utf8.count))
        let path = result.objectValue?["path"]?.stringValue
        if speaksSessionAuthority, let path, !path.isEmpty,
           let mime = result.objectValue?["mime"]?.stringValue, !mime.isEmpty {
            try media?.append(path: path, mime: mime, client: self, session: sessionId)
        }
        return path
    }

    /// Hermes' own audio and video extensions (`agent/media_input.py`
    /// AUDIO_EXTENSIONS, VIDEO_EXTENSIONS): the files `media.attach_bytes`
    /// takes. Hermes decides per model whether one goes in natively.
    nonisolated static let nativeClipExtensions: Set<String> = [
        "wav", "mp3", "m4a", "aac", "ogg", "oga", "opus", "flac", "weba", "aiff", "aif", "amr",
        "mp4", "mov", "m4v", "mkv", "avi", "mpeg", "mpg", "3gp", "wmv", "flv", "webm"
    ]

    static func isNativeClip(filename: String) -> Bool {
        nativeClipExtensions.contains(URL(fileURLWithPath: filename).pathExtension.lowercased())
    }

    /// `media.attach_bytes` refused the clip or doesn't exist (a Hermes
    /// before 1.0.4: -32601; a file Hermes doesn't read as audio or video:
    /// 4016 or 4018, or the authority's contract check, a 4001
    /// `invalid_params`): it still goes up, as a file. Any other 4001
    /// would refuse a file too, so the send fails.
    static func isNativeClipRefusal(_ error: Error) -> Bool {
        if isMissingRPCMethod(error) { return true }
        guard let rpcError = error as? RpcError else { return false }
        return rpcError.code == 4016 || rpcError.code == 4018
            || (rpcError.code == 4001 && rpcError.reason == "invalid_params")
    }

    /// A local ownership check failed before dispatch. This is a definite
    /// refusal, never an ambiguous transport cancellation.
    struct MediaNotSent: Error {}

    /// One composer operation owns its authority uploads. Other sends, even
    /// to this same chat while an upload awaits, have no way to claim them.
    @MainActor final class PromptMedia {
        private var sender: HermesClient
        private let session: String
        private let profile: String?
        private var images: [[String: String]] = []
        private var consumed = false

        init(_ sender: HermesClient, session: String) {
            self.sender = sender
            self.session = session
            profile = sender.sessionProfile(for: session) ?? sender.profile
        }

        /// A reconnect replaced the client between the upload and the send.
        /// Only for a caller that knows it's the same dashboard.
        func move(to client: HermesClient) {
            sender = client
        }

        fileprivate func verify(_ client: HermesClient, session: String) throws {
            guard self.session == session,
                  sender === client || sender.socketHolder === client,
                  profile == (client.sessionProfile(for: session) ?? client.profile)
            else { throw MediaNotSent() }
        }

        fileprivate func append(path: String, mime: String, client: HermesClient, session: String) throws {
            try verify(client, session: session)
            guard !consumed else { throw MediaNotSent() }
            images.append(["path": path, "mime": mime])
        }

        fileprivate func take(for client: HermesClient, session: String, hidden: Bool) throws -> [[String: String]] {
            guard !consumed else { throw MediaNotSent() }
            guard !images.isEmpty else { return [] }
            try verify(client, session: session)
            guard !Task.isCancelled else { throw MediaNotSent() }
            guard !hidden, client.speaksSessionAuthority else { throw MediaNotSent() }
            consumed = true
            return images
        }

        fileprivate func remove(_ path: String) {
            images.removeAll { $0["path"] == path }
        }
    }

    /// The immediate retry hint is separate from each request’s proof of delivery.
    private struct RetryKey: Hashable {
        let server: String
        let profile: String?
        let session: String
    }
    private struct UnansweredPrompt {
        let id: String
        let at: Date
        let text: String
        let stagedPaths: [String]
    }
    @MainActor private static var unansweredSubmissions: [RetryKey: UnansweredPrompt] = [:]
    /// How long after an unanswered send the same words still count as it.
    static let unansweredSubmissionWindow: TimeInterval = 5 * 60

    /// Takes back an image staged with `attachImage` before any prompt
    /// used it. On the authority nothing holds it but the next prompt.
    func detachImage(_ sessionId: String, path: String, media: PromptMedia? = nil) async throws {
        if let media {
            try media.verify(self, session: sessionId)
            media.remove(path)
        }
        guard !speaksSessionAuthority else { return }
        _ = try await rpc("image.detach", params: [
            "session_id": sessionId,
            "path": path
        ])
    }

    /// Stages any non-image file (PDFs included) in the session's
    /// attachments folder, the way Hermes Desktop sends files. Returns the
    /// `@file:` reference the prompt must carry: without it the agent is
    /// never told the file is there.
    func attachFile(_ sessionId: String, dataUrl: String, name: String, path: String = "") async throws -> String? {
        let result = try await rpc("file.attach", params: [
            "session_id": sessionId,
            "data_url": dataUrl,
            "name": name,
            "path": path
        ], timeout: Self.uploadTimeout(forPayloadCharacters: dataUrl.utf8.count))
        let reference = Self.fileAttachmentReference(from: result)
        if let reference, VoiceMessage.isVoiceMessageFile(name) {
            voiceMessageFiles[reference] = result.objectValue?["path"]?.stringValue
        }
        return reference
    }

    /// The `@file:` reference from a `file.attach` reply: its `ref_text`,
    /// else one built from the staged path (a reply without `ref_text`).
    static func fileAttachmentReference(from result: AnyCodable) -> String? {
        let object = result.objectValue
        if let reference = object?["ref_text"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           reference.hasPrefix("@file:"), reference.count > "@file:".count {
            return reference
        }
        let path = [object?["ref_path"], object?["path"]]
            .compactMap { $0?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let path else { return nil }
        return "@file:\(formatReferenceValue(path))"
    }

    /// Quotes a reference value that holds whitespace, brackets or quotes so
    /// Hermes reads it back whole (its `format_reference_value`).
    nonisolated static func formatReferenceValue(_ value: String) -> String {
        guard value.rangeOfCharacter(from: referenceValueQuotingCharacters) != nil else { return value }
        for quote in ["`", "\"", "'"] where !value.contains(quote) {
            return "\(quote)\(value)\(quote)"
        }
        return value
    }

    nonisolated private static let referenceValueQuotingCharacters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "()[]{}<>\"'`"))

    // MARK: - Cron

    func listCronJobs() async throws -> [CronJob] {
        let result = try await rpc("cron.list")
        let arr = result.objectValue?["jobs"]?.arrayValue ?? result.arrayValue ?? []
        return arr.compactMap { try? JSONDecoder().decode(CronJob.self, from: JSONSerialization.data(withJSONObject: $0.anyValue)) }
    }

    func cronRuns() async throws -> [CronRun] {
        let result = try await rpc("cron.runs")
        let arr = result.objectValue?["runs"]?.arrayValue ?? result.arrayValue ?? []
        return arr.compactMap { try? JSONDecoder().decode(CronRun.self, from: JSONSerialization.data(withJSONObject: $0.anyValue)) }
    }

    // MARK: - Hermes Scheduled-Job Inbox

    /// Profile-scoped scheduled-job Inbox (`gateway/session_inbox.py`: `inbox.list`).
    /// Older servers without Inbox answer JSON-RPC `-32601` (`isMissingRPCMethod`).
    /// `profile`: another profile's store on this gateway (All profiles,
    /// issue 4615); nil reads the client's own.
    func inboxList(limit: Int = HermesInboxListResponse.defaultLimit, profile: String? = nil) async throws -> HermesInboxListResponse {
        let bounded = max(1, min(HermesInboxListResponse.defaultLimit, limit))
        var params: [String: Any] = ["limit": bounded]
        if let profile { params["profile"] = profile }
        let result = try await rpc("inbox.list", params: params)
        return HermesInboxListResponse.decode(from: result)
    }

    /// Marks one Inbox run session read (`read == true`) or unread (`read == false`)
    /// via Hermes' `inbox.read` RPC, updating the backend `last_read_at` watermark.
    /// Returns the resulting `unread` flag reported by the server.
    @discardableResult
    func inboxMarkRead(sessionID: String, read: Bool = true, profile: String? = nil) async throws -> Bool {
        var params: [String: Any] = ["session_id": sessionID, "read": read]
        if let profile { params["profile"] = profile }
        let result = try await rpc("inbox.read", params: params)
        return result.objectValue?["unread"]?.boolValue ?? !read
    }

    // MARK: - Group Chats

    /// THE Group Chat capability call (`groups.capabilities`). A gateway old
    /// enough to lack the method has no hosted rooms; callers classify the
    /// thrown error with `isMissingRPCMethod`. Like the bot roster, rooms are
    /// gateway-wide, so every `groups.*` call below is sent UNSCOPED — the
    /// contract's optional `profile` param is multiplexed-gateway routing,
    /// and the dashboard profile context must never shrink the room catalog.
    func groupsCapabilities() async throws -> GroupCapabilities {
        let result = try await rpc("groups.capabilities", params: nil, scoped: false)
        guard let capabilities = GroupCapabilitiesDecoder.decode(result) else {
            throw HermesError.invalidResponse
        }
        return capabilities
    }

    /// Rooms hosted by the current gateway, most recently changed first.
    func groupsList(
        includeDisbanded: Bool = false,
        limit: Int? = nil,
        offset: Int? = nil
    ) async throws -> (rooms: [GroupRoom], nextOffset: Int?) {
        var params: [String: Any] = ["include_disbanded": includeDisbanded]
        if let limit { params["limit"] = limit }
        if let offset { params["offset"] = offset }
        let result = try await rpc("groups.list", params: params, scoped: false)
        guard let object = result.objectValue, let rows = object["rooms"]?.arrayValue else {
            throw HermesError.invalidResponse
        }
        return (rows.compactMap { GroupDecoders.room($0) }, Self.exactIntValue(object["next_offset"]))
    }

    /// Create a hosted room on the current gateway. `roomID` is the CLIENT-
    /// MINTED room identity AND idempotency key (the contract's mandatory
    /// field; the gateway's validator accepts ^[A-Za-z0-9][A-Za-z0-9._:-]*$
    /// up to 128 chars — a UUID fits). `members` carries this client's
    /// proposed roster rows (`member_id`/`profile`/`handle`/`display_name`
    /// for local bots); the gateway re-validates the frozen 2–6 roster and
    /// refuses ambiguous, duplicated, or reserved handles.
    func groupsCreate(roomID: String, name: String, members: [[String: Any]]) async throws -> GroupRoom {
        let result = try await rpc(
            "groups.create",
            params: ["room_id": roomID, "name": name, "members": members],
            scoped: false
        )
        guard let room = GroupDecoders.room(result.objectValue?["room"]) else {
            throw HermesError.invalidResponse
        }
        return room
    }

    /// One room's replay cursor, authority state, and live driver status.
    /// Tombstoned rooms are OPTED INTO by default: a poller must be able to
    /// OBSERVE a disband (`disbanded_at` set) to close its surface — with
    /// the default `false` the gateway answers "room not found" instead of
    /// the tombstone.
    func groupsState(roomID: String, includeDisbanded: Bool = true)
        async throws -> (room: GroupRoom, driverStatus: GroupDriverStatus?) {
        let result = try await rpc(
            "groups.state",
            params: ["room_id": roomID, "include_disbanded": includeDisbanded],
            scoped: false
        )
        guard let room = GroupDecoders.room(result.objectValue?["room"]) else {
            throw HermesError.invalidResponse
        }
        return (room, GroupDecoders.driverStatus(
            result.objectValue?["driver_status"], context: result.objectValue?["context"]
        ))
    }

    /// Save one room's settings (`groups.context`): purpose, shared notes
    /// and, where the host routes, who answers. IDEMPOTENT by `eventID`:
    /// a retry with the same id returns the first save. Returns the
    /// settings the host kept.
    func groupsContext(roomID: String, eventID: String, context: GroupRoomContext, includesRouting: Bool)
        async throws -> GroupRoomContext {
        var params: [String: Any] = [
            "room_id": roomID,
            "event_id": eventID,
            "purpose": context.purpose,
            "notes": context.notes,
        ]
        // Left out, the host keeps the room's routing as it is.
        if includesRouting {
            params["routing"] = context.routing.rawValue
            params["lead_member_id"] = context.leadMemberID
        }
        let result = try await rpc("groups.context", params: params, scoped: false)
        guard let saved = result.objectValue?["context"]?.objectValue else { throw HermesError.invalidResponse }
        return GroupRoomContext(object: saved)
    }

    /// Edit an idle room's roster (`groups.members.update`, Hermes 1.0):
    /// `members` is the whole roster after the change, the kept members'
    /// rows as the host gave them. IDEMPOTENT by `eventID`, and refused when
    /// the room changed since `expectedRevision` or is mid-turn. The room
    /// log gets a `room.members_changed` event; a member added catches up
    /// from the room's purpose, notes and recent messages on its first turn.
    func groupsMembersUpdate(roomID: String, eventID: String, expectedRevision: Int, members: [[String: Any]])
        async throws -> GroupRoom {
        let result = try await rpc(
            "groups.members.update",
            params: ["room_id": roomID, "event_id": eventID, "expected_revision": expectedRevision, "members": members],
            scoped: false
        )
        guard let room = GroupDecoders.room(result.objectValue?["room"]) else { throw HermesError.invalidResponse }
        return room
    }

    /// Give a discussion paused at its cap one more budget of rounds and
    /// messages (`groups.continue`, Hermes 0.23).
    func groupsContinue(roomID: String, discussionEventID: String) async throws {
        _ = try await rpc(
            "groups.continue",
            params: ["room_id": roomID, "discussion_event_id": discussionEventID],
            scoped: false
        )
    }

    /// Append one inert `message.user` event. IDEMPOTENT: `eventID` is the
    /// client retry key — a retry after an ambiguous failure MUST reuse the
    /// same id; the gateway maps it to the server-owned `user:<sha256>` id,
    /// so the second send deduplicates instead of posting a twin. The actor
    /// is server-owned; the payload is exactly `{text, thread_id}`.
    func groupsSend(
        roomID: String,
        eventID: String,
        text: String,
        threadID: String,
        attachments: [GroupRoomAttachment] = []
    ) async throws -> GroupSendResult {
        var payload: [String: Any] = ["text": text, "thread_id": threadID]
        if !attachments.isEmpty { payload["attachments"] = attachments.map(\.manifest) }
        let result = try await rpc(
            "groups.send",
            params: [
                "room_id": roomID,
                "event_id": eventID,
                "payload": payload,
            ],
            scoped: false
        )
        guard let object = result.objectValue,
              let event = GroupDecoders.event(object["event"]) else {
            throw HermesError.invalidResponse
        }
        return GroupSendResult(
            event: event,
            accepted: object["accepted"]?.boolValue ?? true,
            driverStarted: object["driver_started"]?.boolValue ?? false
        )
    }

    /// A room file's way up or down: up to 15 MB over a slow link.
    static let roomAttachmentTimeout: TimeInterval = 180

    /// Keep one file for a later `groups.send` manifest
    /// (`groups.attachment.upload`). Idempotent per `uploadID`: a retry
    /// with the same file returns the same attachment.
    func groupsAttachmentUpload(
        roomID: String,
        uploadID: String,
        kind: String,
        name: String,
        mime: String,
        dataBase64: String
    ) async throws -> GroupRoomAttachment {
        let result = try await rpc(
            "groups.attachment.upload",
            params: [
                "room_id": roomID,
                "upload_id": uploadID,
                "kind": kind,
                "name": name,
                "mime": mime,
                "data_base64": dataBase64,
            ],
            // Up to 15 MB goes up as base64: at least 64 KB a second, as
            // the plugin's room files allow.
            timeout: max(Self.roomAttachmentTimeout, TimeInterval(dataBase64.utf8.count) / 65_536),
            scoped: false
        )
        guard let saved = GroupRoomAttachment(wire: result) else { throw HermesError.invalidResponse }
        return saved
    }

    /// One sent room file's bytes as a data URL (`groups.attachment.download`).
    func groupsAttachmentDownload(roomID: String, eventID: String, attachmentID: String, size: Int = 0)
        async throws -> String {
        let result = try await rpc(
            "groups.attachment.download",
            params: ["room_id": roomID, "event_id": eventID, "attachment_id": attachmentID],
            // Its base64 at 64 KB a second, as the upload.
            timeout: max(Self.roomAttachmentTimeout, TimeInterval(min(max(size, 0), GroupRoomAttachment.maxBytes)) * 4 / 3 / 65_536),
            scoped: false
        )
        guard let object = result.objectValue,
              let data = object["data_base64"]?.stringValue, !data.isEmpty else {
            throw HermesError.invalidResponse
        }
        let mime = object["mime"]?.stringValue ?? "application/octet-stream"
        return "data:\(mime);base64,\(data)"
    }

    /// One monotonic room-log delta after `sinceSeq`, bounded by the page
    /// limit (the gateway's own `max_log_limit` is the hard ceiling).
    func groupsLog(
        roomID: String,
        sinceSeq: Int,
        limit: Int? = nil,
        includeDisbanded: Bool = false
    ) async throws -> GroupLogPage {
        var params: [String: Any] = [
            "room_id": roomID,
            "since_seq": sinceSeq,
            "include_disbanded": includeDisbanded,
        ]
        if let limit { params["limit"] = limit }
        let result = try await rpc("groups.log", params: params, scoped: false)
        guard let page = GroupDecoders.logPage(result) else { throw HermesError.invalidResponse }
        return page
    }

    /// Permanently tombstone a hosted room. The gateway stops the room's
    /// work and revokes peer routes before writing the tombstone.
    func groupsDisband(roomID: String) async throws {
        _ = try await rpc("groups.disband", params: ["room_id": roomID], scoped: false)
    }

    /// Durably cancel queued or running work for one room. Only offered
    /// when `groupsCapabilities` advertised the method.
    func groupsStop(roomID: String) async throws -> Int {
        let result = try await rpc("groups.stop", params: ["room_id": roomID], scoped: false)
        return Self.exactIntValue(result.objectValue?["cancelled"]) ?? 0
    }

    /// Answer one member's pending approval (`groups.approve`). Every field
    /// comes from the `pending_actions` row: the gateway resolves only the
    /// exact request it is still holding and refuses a stale one. Only
    /// offered when `groupsCapabilities` advertised the method.
    ///
    /// Returns false when the gateway answered but resolved nothing: a local
    /// member's `result` is its `approval.respond` answer, whose `resolved`
    /// count is 0 once the request settled elsewhere. A peer member's receipt
    /// carries no count and counts as delivered.
    func groupsApprove(roomID: String, approval: GroupPendingApproval, choice: String) async throws -> Bool {
        let result = try await rpc(
            "groups.approve",
            params: [
                "room_id": roomID,
                "member_id": approval.memberID,
                "task_id": approval.taskID,
                "execution_generation": approval.executionGeneration,
                "choice": choice,
                "request_id": approval.requestID,
            ],
            scoped: false
        )
        guard let receipt = result.objectValue?["result"]?.objectValue,
              let resolved = receipt["resolved"] else { return true }
        return (Self.exactIntValue(resolved) ?? 1) > 0
    }

    // delegateAgentActivity moved to StreamEventParser
}

// MARK: - Supporting Types

struct ProviderInfo: Equatable {
    let name: String
    let models: [ModelInfo]
    /// Display name and alternate spellings Hermes accepts for this row. A
    /// saved `model.provider` can use any of them (e.g. `custom:<key>` for a
    /// row whose slug is the bare key), so matching on `name` alone misses it.
    var displayName: String? = nil
    var aliases: [String] = []
    /// Hermes marks the row backing the configured main model.
    var isCurrent = false
    /// Per-model speed support from the row's `capabilities`, keyed by
    /// model id. Empty on gateways that don't send it.
    var speedCapabilities: [String: ModelSpeedCapability] = [:]
    /// The models that take fewer reasoning levels than Hermes' full
    /// ladder, from the row's `capabilities`, keyed by model id. A model
    /// that isn't here takes them all, as far as Hermes says.
    var reasoningCapabilities: [String: ModelReasoningCapability] = [:]
    /// The row's subscription windows or rate limit, from Hermes' cache;
    /// nil for a provider that reports none (most API keys).
    var quota: ProviderQuota? = nil
    /// Models Hermes lists but this account can't use.
    var unavailableModels: Set<String> = []
    /// Listed with a sign-in that no longer works (`authenticated` false).
    var isSignedOut = false
    /// The ids Edit left out of `models` (`ModelVisibility.visible`): a
    /// hidden model still shows as its id where it's in use.
    var hiddenModelIDs: Set<String> = []

    /// Whether `model` offers Ultrafast on this route and account. Nil when
    /// the row says nothing about the model.
    func offersUltrafast(_ model: String) -> Bool? {
        Self.entry(for: model, in: speedCapabilities).map(\.ultrafast)
    }

    /// The levels of `levels` that `model` takes on this route, in their
    /// order: the ones it declares, less Off where the route refuses it.
    /// Where it declares none, or none that a setting offers (only words
    /// Conduit doesn't list, too), the rest of them: a picker is never
    /// empty, and never offers an Off the route refuses.
    func reasoningLevels(
        for model: String,
        of levels: [ReasoningEffortLevel] = ReasoningEffortLevel.allCases
    ) -> [ReasoningEffortLevel] {
        guard let caps = Self.entry(for: model, in: reasoningCapabilities) else { return levels }
        let allowed = caps.canDisable ? levels : levels.filter { $0 != .off }
        let declared = allowed.filter { caps.efforts.contains($0.rawValue) }
        return declared.isEmpty ? allowed : declared
    }

    /// What a model is called where its id isn't beside it: its label, or
    /// its id when it has none or it's another model's label or id here.
    /// A model hidden with Edit shows as its id, so its label takes none
    /// from one that's shown, but its id does. The whole row with its
    /// filters names a model as the filtered lists do.
    func title(for model: ModelInfo, hiding visibility: ModelVisibility = ModelVisibility()) -> String {
        let isHidden = { (id: String) in visibility.isHidden(model: id, provider: self) }
        guard let label = model.label, !hiddenModelIDs.contains(label),
              !models.contains(where: {
                  $0.id != model.id && ($0.id == label || ($0.label == label && (!isHidden($0.id) || isHidden(model.id))))
              }) else { return model.id }
        return label
    }

    private static func entry<Capability>(for model: String, in capabilities: [String: Capability]) -> Capability? {
        if let exact = capabilities[model] { return exact }
        let wanted = normalized(model)
        return capabilities.first { normalized($0.key) == wanted }?.value
    }

    /// True when `provider` is this row's own slug, in any case.
    func isNamed(_ provider: String) -> Bool {
        Self.normalized(name) == Self.normalized(provider)
    }

    /// True when `provider` names this row by slug, display name or alias,
    /// mirroring Hermes Desktop's `catalogProviderMatches`.
    func matches(_ provider: String) -> Bool {
        let wanted = Self.normalized(provider)
        guard !wanted.isEmpty else { return false }
        return ([name, displayName ?? ""] + aliases).contains { Self.normalized($0) == wanted }
    }

    /// Picker label: the catalog's display name, else the slug.
    var title: String {
        let display = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return display.isEmpty ? name : display
    }

    static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// The gateway's answer to `config.set model`.
struct ModelSwitchOutcome: Equatable {
    /// The model Hermes resolved the pick to (aliases expand).
    let model: String
    /// Nothing was switched; the user must confirm `confirmMessage` first.
    let confirmRequired: Bool
    let confirmMessage: String
    /// The session is mid-turn; the switch applies when the next turn starts.
    let deferred: Bool

    init(model: String, confirmRequired: Bool = false, confirmMessage: String = "", deferred: Bool = false) {
        self.model = model
        self.confirmRequired = confirmRequired
        self.confirmMessage = confirmMessage
        self.deferred = deferred
    }

    init(from result: AnyCodable, requestedModel: String) {
        let object = result.objectValue ?? [:]
        // Hermes reports the resolved model name, but a gateway that echoes
        // the raw request would hand back "<model> --provider <p> --session";
        // keep only the model part so the flags never reach `runtime.model`.
        let rawValue = object["value"]?.stringValue ?? ""
        let value = (rawValue.range(of: " --").map { String(rawValue[..<$0.lowerBound]) } ?? rawValue)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // `warning` is Hermes' legacy alias for `confirm_message`.
        let message = [object["confirm_message"]?.stringValue, object["warning"]?.stringValue]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        self.init(
            model: value.isEmpty ? requestedModel : value,
            confirmRequired: object["confirm_required"]?.boolValue ?? false,
            confirmMessage: message,
            deferred: object["deferred"]?.boolValue ?? false
        )
    }
}

struct ModelSpeedCapability: Equatable {
    var fast: Bool
    /// Hermes sets it only when `ultrafast_offered` passes, which on the
    /// ChatGPT route reads the account's own Codex catalog.
    var ultrafast: Bool
}

/// What Hermes says of a model that narrows its reasoning levels.
struct ModelReasoningCapability: Equatable {
    /// `reasoning_efforts`: the levels the model declares it takes, by
    /// config.yaml or Hermes' own list of local models, "none" for Off
    /// among them. Empty when it declares none.
    var efforts: [String] = []
    /// `can_disable_reasoning`: false on a route that refuses Off.
    var canDisable = true

    /// The models of a `model.options` row that take fewer levels than the
    /// full ladder, by id.
    static func byModel(in row: [String: Any]) -> [String: ModelReasoningCapability] {
        (row["capabilities"] as? [String: Any] ?? [:]).compactMapValues { value in
            guard let caps = value as? [String: Any] else { return nil }
            let efforts = (caps["reasoning_efforts"] as? [Any] ?? []).compactMap { ($0 as? String)?.lowercased() }
            let canDisable = caps["can_disable_reasoning"] as? Bool ?? true
            guard !efforts.isEmpty || !canDisable else { return nil }
            return ModelReasoningCapability(efforts: efforts, canDisable: canDisable)
        }
    }
}

struct ModelInfo: Equatable {
    let id: String
    let label: String?
    let reasoningCapable: Bool
}

extension ProviderInfo {
    init?(from codable: AnyCodable) {
        let object = codable.objectValue ?? [:]
        guard let name = object["slug"]?.stringValue ?? object["id"]?.stringValue ?? object["name"]?.stringValue,
              !name.isEmpty else { return nil }
        self.name = name
        self.displayName = object["name"]?.stringValue
        self.aliases = (object["aliases"]?.arrayValue ?? []).compactMap(\.stringValue)
        self.isCurrent = object["is_current"]?.boolValue ?? false
        self.unavailableModels = Set((object["unavailable_models"]?.arrayValue ?? []).compactMap(\.stringValue))
        self.isSignedOut = object["authenticated"]?.boolValue == false
        let row = codable.anyValue as? [String: Any]
        self.quota = row.flatMap(ProviderQuota.init(row:))
        self.reasoningCapabilities = row.map(ModelReasoningCapability.byModel(in:)) ?? [:]
        self.speedCapabilities = (object["capabilities"]?.objectValue ?? [:]).reduce(into: [:]) { result, entry in
            guard let caps = entry.value.objectValue else { return }
            result[entry.key] = ModelSpeedCapability(
                fast: caps["fast"]?.boolValue ?? false,
                ultrafast: caps["ultrafast"]?.boolValue ?? false
            )
        }
        // Names to show for some of the models, by id; the id stays what is
        // picked and saved.
        let labels = object["model_displays"]?.objectValue ?? [:]
        func label(_ sent: AnyCodable?, of id: String) -> String? {
            let label = sent?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return label.isEmpty || label == id ? nil : label
        }
        self.models = (object["models"]?.arrayValue ?? []).compactMap { model in
            if let id = model.stringValue, !id.isEmpty {
                return ModelInfo(id: id, label: label(Self.entry(for: id, in: labels), of: id), reasoningCapable: false)
            }
            let item = model.objectValue ?? [:]
            guard let id = item["id"]?.stringValue ?? item["model"]?.stringValue ?? item["name"]?.stringValue,
                  !id.isEmpty else { return nil }
            return ModelInfo(
                id: id,
                label: label(item["label"], of: id) ?? label(Self.entry(for: id, in: labels), of: id),
                reasoningCapable: item["reasoning"]?.boolValue ?? false
            )
        }
    }

    /// The rows of a `model.options` answer as the composer holds them:
    /// who they are and their models that take fewer reasoning levels than
    /// the full ladder, none of the rest. Every row stays, so a provider is
    /// never read off another one it's an alias of; none where no model
    /// takes fewer.
    static func narrowingReasoning(in answer: [String: Any]) -> [ProviderInfo] {
        let rows = (answer["providers"] as? [Any] ?? []).compactMap { value -> ProviderInfo? in
            guard let row = value as? [String: Any] else { return nil }
            let identity = row.filter { ["slug", "id", "name", "aliases"].contains($0.key) }
            guard var provider = ProviderInfo(from: AnyCodable.from(identity)) else { return nil }
            provider.reasoningCapabilities = ModelReasoningCapability.byModel(in: row)
            return provider
        }
        return rows.contains { !$0.reasoningCapabilities.isEmpty } ? rows : []
    }
}

/// What `reload.mcp` answered: it reloaded, or it asks first.
struct MCPReloadOutcome: Equatable {
    var needsConfirmation: Bool
    /// Hermes' own words, when it sent some.
    var message: String?
    /// The listener held back this chat's change while a turn runs or
    /// waits (`session: busy`); the chat takes it once the turn ends.
    var deferredForChat = false
    /// Configured servers that didn't connect beside what did apply
    /// (`unavailable`), so a partial reload can name them (issue 3695).
    var unavailable: [String] = []

    init(needsConfirmation: Bool, message: String?, deferredForChat: Bool = false, unavailable: [String] = []) {
        self.needsConfirmation = needsConfirmation
        self.message = message
        self.deferredForChat = deferredForChat
        self.unavailable = unavailable
    }

    init(from codable: AnyCodable) {
        let object = codable.objectValue ?? [:]
        needsConfirmation = object["status"]?.stringValue == "confirm_required"
        deferredForChat = object["session"]?.stringValue == "busy"
        unavailable = (object["unavailable"]?.arrayValue ?? []).compactMap { name in
            let trimmed = name.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        let text = object["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        message = (text?.isEmpty ?? true) ? nil : text
    }
}

struct ContextBreakdown {
    /// A new chat's context before its first message, measured by the
    /// plugin (`GET /context/baseline`, plugin 0.212.0+): the same shape.
    static let baselineCapability = "context-baseline"
    static let baselinePath = "/api/plugins/conduit_push/context/baseline"

    /// The baseline's route for the chat's model and route, without its
    /// profile, which the request adds (`DashboardPath.withProfile`).
    static func baselineRoute(model: String, provider: String) -> String {
        let query = [("model", model), ("provider", provider)].compactMap { name, value -> String? in
            guard !value.isEmpty, let encoded = DashboardPath.encodedQueryComponent(value) else { return nil }
            return "\(name)=\(encoded)"
        }
        return query.isEmpty ? baselinePath : "\(baselinePath)?\(query.joined(separator: "&"))"
    }

    var categories: [(id: String, label: String, tokens: Int, color: String)]
    var contextMax: Int
    var contextPercent: Double
    var contextUsed: Int
    var estimatedTotal: Int
    var model: String?

    init(from codable: AnyCodable) {
        let obj = codable.objectValue ?? [:]
        self.categories = (obj["categories"]?.arrayValue ?? []).compactMap { cat in
            guard let id = cat.objectValue?["id"]?.stringValue,
                  let label = cat.objectValue?["label"]?.stringValue else { return nil }
            return (
                id: id,
                label: label,
                tokens: cat.objectValue?["tokens"]?.intValue ?? 0,
                color: cat.objectValue?["color"]?.stringValue ?? "amber"
            )
        }
        self.contextMax = obj["context_max"]?.intValue ?? 0
        self.contextPercent = obj["context_percent"]?.doubleValue ?? 0
        self.contextUsed = obj["context_used"]?.intValue ?? 0
        self.estimatedTotal = obj["estimated_total"]?.intValue ?? 0
        self.model = obj["model"]?.stringValue
    }

    /// Hermes versions have reported `context_percent` both as a 0...1
    /// fraction and a 0...100 percentage. Prefer the actual token totals when
    /// available so the composer ring has one stable representation.
    var resolvedUsed: Int {
        if contextUsed > 0 { return contextUsed }
        if estimatedTotal > 0 { return estimatedTotal }
        return categories.reduce(0) { $0 + $1.tokens }
    }

    var resolvedPercent: Double {
        // Match the desktop client's live gauge. Token arithmetic is useful
        // only for older gateways that omit the explicit usage value; several
        // context engines count categories differently from the active window.
        if contextPercent > 0 { return normalizedPercent(contextPercent) }
        if contextMax > 0, resolvedUsed > 0 {
            return min(max((Double(resolvedUsed) / Double(contextMax)) * 100, 0), 100)
        }
        return 0
    }
}

private func normalizedPercent(_ value: Double) -> Double {
    let percent = (0...1).contains(value) ? value * 100 : value
    return min(max(percent, 0), 100)
}

// Alias for backward compatibility
extension ContextBreakdown {
    var contextCount: Int {
        get { contextUsed }
        set { contextUsed = newValue }
    }
}

enum HermesError: Error, LocalizedError {
    case invalidUrl
    case invalidResponse
    case notConnected
    case connectionClosed
    case timeout(String)
    case steerRejected

    var errorDescription: String? {
        switch self {
        // Read by people who may not run servers: say what happened and
        // what to do, never an RPC method name.
        case .invalidUrl:
            return AppLocalization.string("The dashboard address isn't valid. Check it in Settings > Connection.", table: .connection)
        case .invalidResponse:
            return AppLocalization.string("Hermes sent a reply Conduit didn't understand. Updating Hermes and Conduit usually fixes this.", table: .connection)
        case .notConnected:
            return AppLocalization.string("Conduit isn't connected to Hermes right now. It reconnects on its own, so try again in a moment.")
        case .connectionClosed:
            return AppLocalization.string("The connection to Hermes dropped. Conduit reconnects on its own, so try again in a moment.", table: .connection)
        case .timeout:
            return Self.timeoutMessage
        case .steerRejected: return AppLocalization.string("Hermes could not steer the active response.", table: .connection)
        }
    }

    /// What any request to Hermes that ran out of time tells people.
    static var timeoutMessage: String {
        AppLocalization.string("Hermes didn't answer in time. Check that your Hermes server is running, then try again.")
    }
}

// MARK: - AnyCodable.from helper

extension AnyCodable {
    static func from(_ value: Any) -> AnyCodable {
        if value is NSNull { return .null }
        // 0 and 1 from JSON (a server's timeout or argument) are NSNumbers
        // that `as? Bool` also takes: only a real true/false is a Bool.
        if let number = value as? NSNumber {
            return isBoolean(number) ? .bool(number.boolValue) : .number(number.doubleValue)
        }
        if let v = value as? Bool { return .bool(v) }
        if let v = value as? Int { return .number(Double(v)) }
        if let v = value as? Double { return .number(v) }
        if let v = value as? String { return .string(v) }
        if let v = value as? [Any] { return .array(v.map { AnyCodable.from($0) }) }
        if let v = value as? [String: Any] { return .object(v.mapValues { AnyCodable.from($0) }) }
        return .null
    }
}

// MARK: - Message Normalization

/// Hermes' persisted display-projection contract. Some model-facing records —
/// model switches, personality pivots, auto-continuations, background-agent
/// completions, internal wake notices — are persisted as `role=user` rows so
/// strict OpenAI-compatible providers accept them mid-history, while
/// `display_kind` tells clients they are not human-authored messages and
/// `display_content` overrides the physical `content` with the text that
/// should actually be visible. The recognized values mirror Hermes Desktop's
/// transcript hydration; an unrecognized value is deliberately given no
/// display semantics so a future kind can never delete or reinterpret an
/// ordinary visible row.
private enum HermesDisplayKind: String {
    case hidden
    case modelSwitch = "model_switch"
    case personalitySwitch = "personality_switch"
    case autoContinue = "auto_continue"
    case asyncDelegationComplete = "async_delegation_complete"
    case processComplete = "process_complete"
    case internalNotification = "internal_notification"
}

enum MessageNormalizer {

    static func normalizeProjects(_ payload: AnyCodable, profile: String?) -> [ProjectSummary] {
        let records = payload.objectValue?["projects"]?.arrayValue ?? payload.arrayValue ?? []
        return records.compactMap { normalizeProject($0, profile: profile) }
    }

    static func normalizeProject(_ item: AnyCodable, profile: String?) -> ProjectSummary? {
        let object = item.objectValue ?? [:]
        let id = object["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !id.isEmpty else { return nil }
        let title = firstNonEmptyString([
            object["label"], object["name"], object["title"]
        ]) ?? AppLocalization.string("Untitled project", table: .connection)
        let previews = object["preview_sessions"]?.arrayValue
            ?? object["previewSessions"]?.arrayValue
            ?? []
        let isHome = object["isNoProject"]?.boolValue ?? object["is_no_project"]?.boolValue ?? false
        // Only projects created in Hermes have a projects.db row, and their ids
        // are `p_<hex>`. When a gateway omits the flag, any non-Home id without
        // that prefix is treated as auto, so rename and delete fail closed.
        let isAuto = object["isAuto"]?.boolValue
            ?? object["is_auto"]?.boolValue
            ?? (!isHome && !id.hasPrefix("p_"))
        let folderPath = firstNonEmptyString(
            object["folders"]?.arrayValue?.compactMap { $0.objectValue?["path"]?.stringValue }.map(AnyCodable.string) ?? []
        )
        // `projects.tree` emits the project's `primary_path` as `path`, which
        // is null for an explicit project that never had one assigned or
        // whose primary folder was removed. The tree still seeds every
        // declared folder as a repo node, so anchor new conversations at the
        // first repo root, as Hermes Desktop does. Home is excluded from this
        // fallback only: a repo node there must not turn detached sessions
        // into folder-anchored ones.
        let repoPath = isHome ? nil : firstNonEmptyString(
            object["repos"]?.arrayValue?.compactMap { $0.objectValue?["path"]?.stringValue }.map(AnyCodable.string) ?? []
        )
        let previewSessions = normalizeSessions(.array(previews), profile: profile)
        let count = object["session_count"]?.intValue
            ?? object["sessionCount"]?.intValue
            ?? object["session_count"]?.stringValue.flatMap(Int.init)
            ?? previewSessions.count
        return ProjectSummary(
            id: id,
            title: title,
            primaryPath: firstNonEmptyString([object["path"], object["primary_path"], object["primaryPath"]])
                ?? folderPath
                ?? repoPath,
            icon: object["icon"]?.stringValue,
            colorHex: object["color"]?.stringValue,
            isHome: isHome,
            isAuto: isAuto,
            sessionCount: count,
            previewSessions: previewSessions,
            lastActive: (object["lastActive"]?.doubleValue ?? object["last_active"]?.doubleValue).flatMap { normalizedSessionTimestamp($0) }
        )
    }

    static func normalizeProjectSessions(_ payload: AnyCodable, profile: String?) -> ProjectSessionDetail? {
        guard let project = payload.objectValue?["project"]?.objectValue else { return nil }
        let id = project["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !id.isEmpty else { return nil }
        let title = firstNonEmptyString([project["label"], project["name"], project["title"]]) ?? AppLocalization.string("Project")
        let repos = project["repos"]?.arrayValue ?? []
        let multipleRepos = repos.count > 1
        var lanes: [ProjectSessionLane] = []

        for repo in repos {
            let repoObject = repo.objectValue ?? [:]
            let repoLabel = firstNonEmptyString([repoObject["label"], repoObject["path"]]) ?? AppLocalization.string("Workspace")
            for group in repoObject["groups"]?.arrayValue ?? [] {
                let groupObject = group.objectValue ?? [:]
                let groupID = groupObject["id"]?.stringValue ?? UUID().uuidString
                let groupLabel = firstNonEmptyString([groupObject["label"], groupObject["path"]]) ?? AppLocalization.string("Sessions")
                let groupPath = firstNonEmptyString([groupObject["path"], groupObject["cwd"]])
                let sessions = normalizeSessions(.array(groupObject["sessions"]?.arrayValue ?? []), profile: profile)
                guard !sessions.isEmpty else { continue }
                lanes.append(ProjectSessionLane(
                    id: groupID,
                    title: multipleRepos ? "\(repoLabel) · \(groupLabel)" : groupLabel,
                    sessions: sessions,
                    path: groupPath == groupLabel ? nil : groupPath
                ))
            }
        }

        if lanes.isEmpty {
            let previews = project["preview_sessions"]?.arrayValue ?? project["previewSessions"]?.arrayValue ?? []
            let sessions = normalizeSessions(.array(previews), profile: profile)
            if !sessions.isEmpty {
                lanes = [ProjectSessionLane(id: "\(id)-recent", title: AppLocalization.string("Recent"), sessions: sessions)]
            }
        }
        return ProjectSessionDetail(id: id, title: title, lanes: lanes)
    }

    static func normalizeSessions(_ payload: AnyCodable, profile: String?) -> [SessionSummary] {
        let records: [AnyCodable]
        if let arr = payload.arrayValue {
            records = arr
        } else if let sessions = payload.objectValue?["sessions"]?.arrayValue {
            records = sessions
        } else {
            records = []
        }

        // Kanban workers, tool integrations and one-shot runs aren't chats
        // (SessionSource.hermesInternalSources), nor are workers stored
        // before Hermes tagged them: every list built here leaves them out,
        // whatever the server filtered (the `session.list` fallback, project
        // lanes and previews included).
        let chats = records.filter {
            let obj = $0.objectValue
            let source = obj?["source"]?.stringValue
            return !SessionSource.isHermesInternalSource(source)
                && !SessionSource.isLegacyKanbanWorker(source: source, preview: obj?["preview"]?.stringValue)
        }
        return chats.enumerated().map { index, item in
            let obj = item.objectValue ?? [:]
            let runtimeSessionId = obj["session_id"]?.stringValue
            let id = runtimeSessionId ?? obj["id"]?.stringValue ?? String(index)
            let explicitStoredSessionId = ["stored_session_id", "storedSessionId"]
                .compactMap { obj[$0]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            let storedSessionId = explicitStoredSessionId ?? {
                // The legacy catalog shape exposes the durable ID as `id`
                // alongside a separate runtime `session_id`. A lone `id` is
                // ambiguous, so do not label it as a verified stored ID.
                guard runtimeSessionId != nil else { return nil }
                return obj["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            }()

            // Collect alternate IDs
            let altKeys = ["session_id", "id", "stored_session_id", "runtime_session_id", "session_key"]
            // A compressed chat is listed under its newest segment, and
            // `_lineage_ids` names every segment of it. The gateway's resume
            // answers for the chat's owner, which can be any of them (a
            // middle one too), so each is this chat's id (issue 3276).
            let lineageIds = (obj["_lineage_ids"]?.arrayValue ?? []).compactMap {
                $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let altIds = Set((altKeys.compactMap { obj[$0]?.stringValue } + lineageIds).filter { $0 != id && !$0.isEmpty })

            let explicitProfile = [
                "profile", "profile_name", "profileName", "profile_id", "profileId"
            ]
                .compactMap { obj[$0]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            let messageCount = ["message_count", "messageCount"].compactMap { key -> Int? in
                if let count = obj[key]?.intValue {
                    return count
                }
                if let count = obj[key]?.stringValue {
                    return Int(count)
                }
                return nil
            }.first

            return SessionSummary(
                id: id,
                storedSessionId: storedSessionId,
                alternateIds: Array(altIds),
                title: listTitle(in: obj) ?? AppLocalization.string("Untitled conversation"),
                model: obj["model"]?.stringValue ?? "Hermes",
                updatedLabel: sessionUpdatedLabel(in: obj),
                lastActivityAt: sessionActivityTimestamp(in: obj),
                profile: explicitProfile ?? profile,
                source: classifySource(obj),
                isActive: false,
                isArchived: obj["archived"]?.boolValue ?? false,
                messageCount: messageCount,
                isUnread: obj["unread"]?.boolValue,
                readWatermark: obj["last_read_at"]?.doubleValue,
                isPinned: obj["pinned"]?.boolValue,
                lineageRootId: obj["_lineage_root_id"]?.stringValue,
                // SQLite's 0/1: Hermes turns only `archived` and `pinned` into booleans.
                isAutoArchived: obj["auto_archived"].flatMap { $0.boolValue ?? $0.intValue.map { $0 != 0 } },
                endReason: obj["end_reason"]?.stringValue,
                preview: Self.sessionListPreview(in: obj),
                inboundDMAuthor: InboundDMAuthor.name(inSessionRow: obj),
                isUntitled: obj["title"]?.stringValue == nil ? true : nil
            )
        }
    }

    /// A row's title, else its preview, without what a live call added to
    /// its request: Hermes names a chat after its first message. Nil when a
    /// job's brief was all of it.
    private static func listTitle(in obj: [String: AnyCodable]) -> String? {
        for text in [obj["title"]?.stringValue, obj["preview"]?.stringValue.map({ removingTurnContext($0, stored: true) })] {
            guard let text else { continue }
            let shown = VoicePromptText.line(text)
            if shown == text || !shown.isEmpty { return shown }
        }
        return nil
    }

    /// A row's `preview`, kept only when the row also has a title: an
    /// untitled row already shows its preview as the title.
    static func sessionListPreview(in obj: [String: AnyCodable]) -> String? {
        guard let named = obj["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !named.isEmpty,
              let title = listTitle(in: obj)?.trimmingCharacters(in: .whitespacesAndNewlines),
              // A chat opening with a picture: its preview is that prompt,
              // with the context Hermes stored after the picture.
              let preview = obj["preview"]?.stringValue.map({ VoicePromptText.line(removingTurnContext($0, stored: true)) })?
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !preview.isEmpty,
              preview != title else { return nil }
        return preview
    }

    /// The ordering instant for a session row, so restoration can rank
    /// conversations by ACTUAL activity instead of list position. It reads the
    /// same key list `sessionUpdatedLabel` walks, and deliberately DIVERGES
    /// from it on one point: that function falls through to a weaker field
    /// when a value cannot be formatted, while this returns nil, because an
    /// instant taken from a different field than the one the gateway reported
    /// ranks a row by a moment it does not describe. Units are normalized to
    /// epoch seconds (s/ms/µs/ns).
    ///
    /// The FIRST field the gateway reports is authoritative activity: when it
    /// is present but carries no machine-readable instant (a localized date
    /// string, a placeholder, a non-scalar), the row has NO ordering evidence
    /// and this returns nil. Scanning weaker fields would substitute a
    /// DIFFERENT instant for the one the gateway chose — a wrong-but-plausible
    /// value ranks a row it does not describe, which is worse than ranking it
    /// behind every dated row. Only a MISSING or null field falls through to
    /// the next key.
    static func sessionActivityTimestamp(in object: [String: AnyCodable]) -> TimeInterval? {
        for key in sessionActivityKeys {
            guard let value = object[key], value != .null else { continue }
            switch value {
            case .number(let timestamp):
                return normalizedSessionTimestamp(timestamp)
            case .string(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let timestamp = Double(trimmed) else { return nil }
                return normalizedSessionTimestamp(timestamp)
            default:
                return nil
            }
        }
        return nil
    }

    /// A positive, finite epoch instant in SECONDS from whatever unit the
    /// gateway reported. Gateways differ (and some have changed over time):
    /// seconds are ~1.7e9, milliseconds ~1.7e12, microseconds ~1.7e15,
    /// nanoseconds ~1.7e18. No real instant exceeds ~4e10 seconds (year 3300),
    /// so scaling anything larger down by 1000 until it fits reads every unit
    /// correctly — while a single divide (the old rule) left µs/ns payloads
    /// ranking "newest" forever.
    private static func normalizedSessionTimestamp(_ timestamp: Double) -> TimeInterval? {
        guard timestamp.isFinite else { return nil }
        var seconds = timestamp
        while seconds > 40_000_000_000 {
            seconds /= 1_000
        }
        guard seconds > 0 else { return nil }
        return seconds
    }

    private static let sessionActivityKeys = [
        "last_active", "lastActive", "updated_at", "updatedAt", "updated",
        "last_message_at", "lastMessageAt", "latest_message_at", "latestMessageAt",
        "modified_at", "modifiedAt", "created_at", "createdAt", "timestamp", "time"
    ]

    private static func sessionUpdatedLabel(in object: [String: AnyCodable]) -> String {
        let keys = sessionActivityKeys

        for key in keys {
            guard let value = object[key], value != .null else { continue }
            switch value {
            case .number(let timestamp):
                return formattedSessionTimestamp(timestamp)
            case .string(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if let timestamp = Double(trimmed) {
                    return formattedSessionTimestamp(timestamp)
                }
                return trimmed
            default:
                continue
            }
        }
        return AppLocalization.string("recently")
    }

    /// A row's time as the session list shows it: the time alone today,
    /// else the day and time. The saved chat list re-runs it at launch, so
    /// a row saved yesterday doesn't still read as today's.
    static func formattedSessionTimestamp(_ timestamp: Double) -> String {
        // The SAME unit normalization the ordering instant uses: a µs/ns
        // payload must not display one date and rank by another.
        guard let seconds = normalizedSessionTimestamp(timestamp) else {
            return String(timestamp)
        }
        let date = Date(timeIntervalSince1970: seconds)
        guard date.timeIntervalSince1970 > 0 else { return String(timestamp) }
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    static func classifySource(_ obj: [String: AnyCodable]) -> SessionSource {
        // CRITICAL: classify BEFORE the chat whitelist (build 18 fix).
        // The messaging platforms, webhook and api are NOT in the chat whitelist, so if we
        // test them against it, everything falls through to 'other'.

        let directSources = ["source", "origin", "platform"].compactMap { obj[$0]?.stringValue?.lowercased() }.filter { !$0.isEmpty }
        // A handoff names where the chat went only once it completed: Hermes
        // keeps the platform on a pending or failed one, and that chat is
        // still where it started. A host that reports no state files by the
        // platform, as before.
        let handoffState = (obj["handoff_state"]?.stringValue ?? "").lowercased()
        let handoffSource = handoffState.isEmpty || handoffState == "completed"
            ? (obj["handoff_platform"]?.stringValue ?? "").lowercased()
            : ""

        // Check for cron metadata
        let hasCronMeta = ["cron_job_id", "cron_run_id", "scheduled_job_id", "schedule_id"].contains { obj[$0] != nil && obj[$0] != .null }
        let sessionId = (obj["session_id"]?.stringValue ?? obj["id"]?.stringValue ?? "").lowercased()
        let hasCronSessionId = sessionId.range(of: #"^(?:session[_:-])?cron[_:-]"#, options: .regularExpression) != nil
        let allReported = directSources + (handoffSource.isEmpty ? [] : [handoffSource])
        if hasCronMeta || hasCronSessionId || allReported.contains(where: {
            $0 == "cron" || $0 == "scheduled" || $0 == "scheduler" || $0.hasPrefix("cron:") || $0.hasPrefix("cron_") || $0.hasPrefix("scheduled:")
        }) {
            return .cron
        }

        // Classify external sources (RETURN IMMEDIATELY — do not fall through)
        func classify(_ source: String) -> SessionSource? {
            switch source {
            case "discord": return .discord
            case "telegram": return .telegram
            case "whatsapp", "whatsapp_cloud": return .whatsapp
            case "bluebubbles", "photon", "imessage": return .imessage
            case "wecom", "wecom_callback": return .wecom
            case "webhook", "msgraph_webhook": return .webhook
            case "api", "api-server", "api_server", "server": return .api
            case "slack": return .slack
            case "signal": return .signal
            case "matrix": return .matrix
            case "mattermost": return .mattermost
            case "teams": return .teams
            case "google_chat": return .googleChat
            case "email": return .email
            case "sms": return .sms
            case "irc": return .irc
            case "line": return .line
            case "simplex": return .simplex
            case "weixin": return .wechat
            case "feishu": return .feishu
            case "dingtalk": return .dingtalk
            case "qqbot": return .qq
            case "yuanbao": return .yuanbao
            case "buzz": return .buzz
            case "raft": return .raft
            case "ntfy": return .ntfy
            case "a2a": return .a2a
            default: return nil
            }
        }

        if let classified = directSources.compactMap(classify).first ?? classify(handoffSource) {
            return classified
        }

        let fallback = directSources.first ?? handoffSource
        let chatSources = ["", "desktop", "gateway", "tui", "chat", "web", "dashboard", "mobile", "cli", "local", "default", "unknown"]
        if chatSources.contains(fallback) { return .chat }
        return .other
    }

    /// Hermes' own markers for "nothing to send" (gateway/response_filters.py,
    /// `LIVE_GATEWAY_SILENT_MARKERS`), when they are the whole reply.
    static var silenceMarkers: Set<String> { SilenceMarkers.markers }

    static func isSilenceMarker(_ text: String) -> Bool {
        SilenceMarkers.isMarker(text)
    }

    /// `imageScope` names the session and profile the rows were read from,
    /// so pictures stored inside them can be fetched again (#652).
    static func normalizeMessages(
        _ payload: [AnyCodable],
        imageScope: TranscriptImageScope? = nil
    ) -> [ChatMessage] {
        var messages: [ChatMessage] = []
        var callsById = [String: ChatMessage]()
        // The reply row just read: a tool row straight after it is the call
        // its words led into (a resume's compact rows keep them apart).
        var justSaidID: String?

        for (index, item) in payload.enumerated() {
            let saidID = justSaidID
            justSaidID = nil
            let envelope = item.objectValue ?? [:]
            // Session history can wrap the actual persisted message in a
            // `message`, `payload`, or (when it is itself a message) `data`
            // object. Do not merge an arbitrary `data` field from a stored
            // tool result: those fields are often the tool's own payload.
            let dataMessage = envelope["data"]?.objectValue.flatMap { data -> [String: AnyCodable]? in
                (data["role"] != nil || data["type"] != nil) ? data : nil
            }
            let nested = envelope["message"]?.objectValue
                ?? envelope["payload"]?.objectValue
                ?? dataMessage
                ?? [:]
            let obj = envelope.merging(nested) { _, nestedValue in nestedValue }

            // Hermes' display projection is resolved before any content work.
            // A hidden row is pure model-facing scaffolding (compaction
            // handoffs, interrupted-turn checkpoints) that can be
            // multi-megabyte, so it is dropped before Markdown, compaction
            // scans, reasoning extraction, or tool interpretation — and
            // regardless of its physical role.
            var displayKind = HermesDisplayKind(
                rawValue: (obj["display_kind"]?.stringValue ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
            if displayKind == .hidden { continue }

            let rawRole = (obj["role"]?.stringValue ?? obj["type"]?.stringValue ?? "").lowercased()
            let isToolResult = rawRole == "tool" || rawRole.contains("tool_result") || rawRole.contains("tool-result")
            // A mid-turn steer is persisted as its own `role=user` row typed
            // `display_kind: "steer"`, its text wrapped in Hermes'
            // out-of-band marker. It stays a user row (it IS the user's
            // words, and ordering evidence keeps counting it as a user
            // boundary); only the model-facing marker is removed and the
            // row is tagged so the transcript renders it as a steer.
            let isSteerRow = !isToolResult
                && rawRole == "user"
                && (obj["display_kind"]?.stringValue ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines) == ChatMessage.steerDisplayKind
            // A turn the model's safety filter refused: Hermes took it out of
            // the model's context and kept the user's own message for display,
            // typed `display_kind: "content_refused"`. It stays the user's
            // row (their words); the tag lets the transcript draw it greyed
            // with a notice instead of as a message waiting on a reply.
            let isRefusedRow = !isToolResult
                && rawRole == "user"
                && (obj["display_kind"]?.stringValue ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines) == ChatMessage.contentRefusedDisplayKind
            var role: MessageRole
            switch rawRole {
            case "user": role = .user
            case "system": role = .system
            case "reasoning", "thinking": role = .reasoning
            default: role = isToolResult ? .tool : .assistant
            }
            // The persisted `/messages` endpoint exposes SQLite message IDs as
            // numbers, whereas `session.resume` often has no stable message
            // identifier at all. Preserve either form so both sources retain
            // a deterministic row identity. A resume row that names its
            // stored row (`row_id`, the same number as that row's `id`)
            // takes the id the stored row has, spelled the same way, before
            // any other id it carries, so a refresh that switches between the
            // two sources doesn't re-key the transcript (#1648). Positional
            // ids are the last resort.
            let storedRowID = HermesClient.exactIntValue(obj["row_id"]).flatMap { $0 > 0 ? obj["row_id"] : nil }
            let id = storedRowID?.descriptiveStringValue
                ?? obj["id"]?.stringValue
                ?? obj["id"]?.descriptiveStringValue
                ?? obj["message_id"]?.stringValue
                ?? obj["message_id"]?.descriptiveStringValue
                ?? String(index)

            // `display_content` replaces the physical payload for
            // conversational rows. Tool results keep their legacy handling:
            // upstream only ever projects conversational rows, and a tool
            // output that merely contains display-like fields must not be
            // rewritten. The `??` keeps the physical carrier un-extracted
            // whenever a projection exists.
            let projectedContent = isToolResult ? nil : projectedDisplayContent(in: obj)
            let extractedContent = isToolResult
                ? extractToolOutput(obj)
                : projectedContent ?? (role == .user
                    ? extractUserContent(droppingTurnContextPart(obj["content"] ?? obj["text"] ?? .null))
                    : extractContent(obj["content"] ?? obj["text"] ?? .null))
            // Compaction bookkeeping is removed before role/system/runtime
            // normalization so no summary text — standalone or merged onto a
            // real prompt — can reach a ChatMessage and the renderer.
            //
            // With an explicit display projection the physical carrier is
            // never scanned and the projected text is never re-judged: the
            // legacy delimiter search, the `_compressed_summary` flag, and
            // the summary-prefix guard cannot discard authentic
            // `display_content` (ordering matters here — the compatibility
            // filters are only for rows lacking display metadata).
            let rawContent: String?
            if let projected = projectedContent {
                rawContent = projected
            } else {
                rawContent = visibleContentRemovingCompaction(
                    from: obj,
                    content: extractedContent,
                    isToolResult: isToolResult
                )
            }
            guard var rawContent else {
                continue
            }
            if isSteerRow {
                rawContent = steerText(fromMarker: rawContent)
            }
            // A note Hermes wrote into the chat between turns (a cron report
            // the plugin just shows, a completion nobody was watching) is a
            // `role=user` row typed `internal_notification`. A compaction
            // that folds its summary into that row hands it back without
            // the type: Hermes' display projection unwraps the note's text
            // and drops the carrier's `display_kind`
            // (agent/compaction_display.py), so a reopened chat drew the
            // report as the user's own bubble. The note's metadata, or the
            // cron report's first line where a projection dropped that too,
            // still says what it is.
            if displayKind == nil, rawRole == "user", !isToolResult, !isSteerRow, !isRefusedRow,
               projectedContent == nil, isUntypedNote(metadata: obj["display_metadata"], text: rawContent) {
                displayKind = .internalNotification
                rawContent = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // A reply that is only Hermes' silence marker is the model saying
            // it has nothing to tell the user (a Bot Chat's work update, a
            // cron run). Hermes sends the live turn an empty reply for it, but
            // stores the marker, so a reload reads it back: it shows nothing
            // then too. Its tool calls and commentary stay.
            if role == .assistant, !isToolResult, displayKind == nil {
                rawContent = SilenceMarkers.shown(rawContent)
            }
            // A refused turn stays the user's words, whatever they look like.
            let modelChange = isRefusedRow ? nil : modelChangeActivity(fromText: rawContent)
            let systemNotice = isRefusedRow ? nil : systemNoticeText(fromText: rawContent)
            // A known synthetic display kind never renders as a human turn,
            // even when its persisted role is `user` and its text matches no
            // legacy marker. Unknown kinds keep ordinary normalization.
            if modelChange != nil || systemNotice != nil || (displayKind != nil && !isToolResult) {
                role = .system
            }
            let rowId = durableRowId(in: obj)
            let userContent: (content: String, rawContent: String?, attachments: [Attachment]?) = role == .user
                ? splitUserAttachmentReferences(rawContent, messageId: id, rowId: rowId, imageScope: imageScope, stored: true)
                : (content: rawContent, rawContent: nil, attachments: nil)
            let content: String
            if let displayKind, !isToolResult {
                // `displayKind` is non-nil here only for the known synthetic
                // timeline kinds: hidden rows were already dropped and
                // unknown values fail raw-value decoding above.
                content = timelineNoticeContent(
                    for: displayKind,
                    projected: projectedContent,
                    metadata: obj["display_metadata"],
                    modelChange: modelChange,
                    systemNotice: systemNotice,
                    rawVisible: rawContent
                )
            } else {
                content = modelChange.map {
                    "[Model has been changed to \($0.provider)/\($0.model)]"
                } ?? systemNotice ?? userContent.content
            }

            // Presence, including null or an empty value, is authoritative:
            // raw reasoning can contain commentary intentionally removed by Hermes.
            let reasoning: String? = role == .assistant
                ? (obj["display_reasoning"].map { $0.stringValue ?? "" }
                    ?? extractContent(obj["reasoning"] ?? obj["reasoning_content"] ?? .null))
                : nil
            // This deliberately follows Desktop's persisted-transcript parser:
            // only an assistant row with an actual array of tool calls creates
            // call cards. Treating an object-shaped `tool_calls` field as an
            // invocation turns incidental metadata into a duplicate "Tool"
            // card, often at the end of a later assistant reply.
            let tools = role == .assistant ? extractToolCalls(obj) : []

            if isToolResult {
                let callId = firstNonEmptyString([
                    obj["tool_call_id"], obj["call_id"], obj["tool_use_id"]
                ]) ?? ""
                let name = extractToolName(obj)
                // An ID is authoritative. Desktop falls back to tool name only
                // for legacy rows which genuinely have no call ID; using a
                // name fallback after an ID mismatch can attach an old call's
                // result to every later response.
                let match: ChatMessage?
                if !callId.isEmpty {
                    match = callsById[callId]
                } else if let name, !name.isEmpty {
                    match = messages.reversed().first { candidate in
                        guard let tool = candidate.tool else { return false }
                        return tool.name == name && (tool.output?.isEmpty != false)
                    }
                } else {
                    match = nil
                }
                if let match {
                    var updated = match
                    // A `tool_call` wrapper whose envelope didn't say which
                    // tool it ran takes the name its result was saved under.
                    if !callId.isEmpty, ToolSearchBridge.isWrapper(match.tool?.name),
                       ToolSearchBridge.isConcrete(name), let name {
                        updated.tool?.name = name
                    }
                    updated.tool?.output = content.isEmpty ? (match.tool?.output ?? "") : content
                    updated.tool?.status = .complete
                    updated.tool?.duration = toolDuration(in: obj)
                        ?? ChatStepTiming.elapsed(from: match.timestamp, to: extractTimestamp(obj))
                    if let idx = messages.firstIndex(where: { $0.id == match.id }) {
                        messages[idx] = updated
                        if !callId.isEmpty { callsById[callId] = updated }
                    }
                } else if let name = name as String?, !name.isEmpty {
                    // `session.resume` exposes a compact tool row with a
                    // context preview but deliberately omits its raw output.
                    // Preserve that as input instead of mislabeling it as an
                    // output after a reload.
                    // Its compact row names Tool Search's wrapper, with the
                    // wrapper's envelope as `args`.
                    let rowArgs = obj["args"] ?? obj["arguments"]
                    let wrapped = ToolSearchBridge.isWrapper(name)
                        ? ToolSearchBridge.underlyingCall(rowArgs?.anyValue)
                        : nil
                    let shownName = wrapped?.name ?? name
                    // A conduit_show row keeps its arguments whole (the
                    // show's own, inside Tool Search's envelope): its board
                    // is drawn from them when the row carries no answer, so
                    // a chat rebuilt from a resume (which a read the history
                    // route refused sends it through) keeps its cards
                    // instead of losing every one on the next turn.
                    // Arguments with no cards (a template by name, a
                    // `from_work` show) draw nothing, so the row keeps its
                    // short context preview.
                    let showArgs: String? = shownName.lowercased() != RichCard.toolName ? nil
                        : RichCard.argumentsWithCards(ToolSearchBridge.isWrapper(name)
                            ? wrapped?.arguments
                            : (ToolSearchBridge.argumentsText(rowArgs?.anyValue) ?? nil))
                    let answerless = content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let preview = answerless ? (showArgs ?? extractToolContext(obj)) : nil
                    let m = ChatMessage(
                        id: id, role: .tool, content: "", timestamp: extractTimestamp(obj),
                        author: extractAuthor(obj), reasoning: nil,
                        tool: ToolActivity(
                            id: callId.isEmpty ? nil : callId,
                            name: shownName,
                            input: preview,
                            output: answerless ? nil : content,
                            status: .complete
                        )
                    )
                    if let saidID, messages.last?.id == saidID {
                        messages[messages.count - 1].aside = .beforeTool
                    }
                    messages.append(m)
                }
                continue
            }

            let retainedBefore = messages.count
            // Only whitespace says nothing: no empty thinking card (issue 5455).
            if let reasoning, hasWords(reasoning), !isDuplicateReasoning(reasoning, content) {
                messages.append(ChatMessage(
                    id: "\(id)-reasoning",
                    role: .reasoning,
                    content: reasoning,
                    timestamp: extractTimestamp(obj),
                    author: extractAuthor(obj)
                ))
            }

            let turnDuration = obj["_turnDuration"]?.doubleValue.flatMap {
                $0.isFinite && $0 >= 0 ? $0 : nil
            }
            // Only the server-approved projection is public. Never infer it
            // from provider sidecars or raw reasoning, even if this list is empty.
            if rawRole == "assistant", role == .assistant, displayKind == nil,
               let commentary = obj["display_commentary"]?.arrayValue {
                for (commentaryIndex, value) in commentary.enumerated() {
                    // Commentary that is a silence marker leaves no row, as live.
                    guard let text = value.stringValue.map(SilenceMarkers.shown),
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    var note = ChatMessage(
                        id: "\(id)-commentary-\(commentaryIndex)", role: .assistant,
                        content: text, timestamp: extractTimestamp(obj), author: extractAuthor(obj)
                    )
                    note.historyCommentary = .init(sourceRowId: rowId, sourceTranscriptID: id)
                    note.turnDuration = turnDuration
                    messages.append(note)
                }
            }

            // Timeline-projected rows are never self-improvement reviews, and
            // skipping detection also keeps their physical carrier
            // un-extracted.
            let review = role == .system && displayKind == nil
                ? reviewActivity(from: obj, eventSessionId: nil)
                : nil
            var base = ChatMessage(
                id: id,
                role: role,
                content: content,
                rawContent: modelChange == nil && systemNotice == nil ? userContent.rawContent : rawContent,
                timestamp: extractTimestamp(obj),
                author: extractAuthor(obj),
                reasoning: nil,
                review: review,
                attachments: userContent.attachments,
                displayKind: displayKind?.rawValue
                    ?? (isSteerRow && role == .user ? ChatMessage.steerDisplayKind : nil)
                    ?? (isRefusedRow && role == .user ? ChatMessage.contentRefusedDisplayKind : nil),
                rowId: rowId,
                reactions: messageReactions(fromMetadata: obj["display_metadata"])
            )
            base.turnDuration = turnDuration
            // A finished-agents notice opens to each agent's result, read
            // from the report Hermes wrote for the model, and only when no
            // `display_content` projection replaced it (issue 1553).
            if displayKind == .asyncDelegationComplete, projectedContent == nil, !isToolResult {
                base.delegationReport = DelegationReport.parse(rawContent)
            }
            // Held for the next turn: until it starts, Hermes keeps it ahead
            // of the running turn's reply (issue 2764).
            if role == .user, displayMetadataObject(obj["display_metadata"])?[Self.queuedPromptMetadataKey]?.boolValue == true {
                base.isQueuedPrompt = true
            }
            // A client's own submission, or a row the gateway brought in:
            // what lets a DM's inbound rows take their writer's name and
            // nothing else (InboundDMAuthor). A kind Conduit doesn't know
            // isn't plainly either, so its row stays unknown.
            let hasUnknownKind = base.displayKind == nil
                && obj["display_kind"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            if role == .user, !hasUnknownKind {
                base.operatorSubmitted = InboundDMAuthor.operatorSubmitted(metadata: obj["display_metadata"])
            }

            // External session history occasionally includes a role-less
            // metadata envelope after the last real message. It normalizes to
            // `.assistant` with no text or tool calls; rendering that record
            // creates a phantom agent header with only its timestamp/actions.
            // Keep intentionally empty user rows (they can carry a locally
            // cached image attachment) and tool-only assistant rows, but omit
            // an assistant row that has no visible content of its own.
            // Nor does a thinking row of only whitespace draw a card.
            let keptBase = role == .reasoning
                ? hasWords(content)
                : !content.isEmpty || (role != .assistant && tools.isEmpty)
            if keptBase {
                if role == .assistant, base.displayKind == nil {
                    if !tools.isEmpty {
                        base.aside = .beforeTool
                    } else {
                        justSaidID = base.id
                    }
                }
                messages.append(base)
            } else if turnDuration != nil, tools.isEmpty, messages.count > retainedBefore {
                messages[messages.count - 1].turnDuration = turnDuration
            }

            for (toolIndex, tool) in tools.enumerated() {
                var callRow = ChatMessage(
                    id: "\(id)-tool-\(toolIndex)", role: .tool, content: "",
                    timestamp: base.timestamp, author: base.author, tool: tool
                )
                if !keptBase, toolIndex == 0, turnDuration != nil {
                    callRow.turnDuration = turnDuration
                }
                messages.append(callRow)
                if let toolId = tool.id { callsById[toolId] = callRow }
            }
        }

        return collapseDuplicateInterruptCorrections(in: messages)
    }

    /// `display_content` is the authoritative visible payload whenever the
    /// field exists — including an explicit empty string, JSON null, or an
    /// odd scalar, all of which resolve to authoritative empty text rather
    /// than a fallback. Field presence is the authority boundary: once the
    /// field exists, the physical carrier must never resurface, because a
    /// malformed projection falling back to physical content could expose
    /// model-facing internal rows. Nil return therefore means exactly
    /// "field absent".
    private static func projectedDisplayContent(in obj: [String: AnyCodable]) -> String? {
        guard let value = obj["display_content"] else { return nil }
        return extractContent(value)
    }

    /// Hermes' `display_metadata` mark on a message it holds for the next
    /// turn (QUEUED_PROMPT_METADATA_KEY).
    static let queuedPromptMetadataKey = "_queued_prompt"

    /// `display_metadata` may arrive as a JSON object (current servers) or as
    /// unparsed JSON text (older backends). Anything malformed degrades to
    /// nil so a bad sidecar can never fail session normalization.
    private static func displayMetadataObject(_ value: AnyCodable?) -> [String: AnyCodable]? {
        guard let value else { return nil }
        if let object = value.objectValue { return object }
        guard let text = value.stringValue,
              let data = text.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let object = parsed as? [String: Any] else {
            return nil
        }
        return object.mapValues { AnyCodable.from($0) }
    }

    /// The durable `messages.id` a reaction addresses. A gateway resume row
    /// names it `row_id`; a REST transcript row carries it as its numeric
    /// `id` (a string `id` is some other identity, never a row address).
    static func durableRowId(in obj: [String: AnyCodable]) -> Int? {
        let rowId = HermesClient.exactIntValue(obj["row_id"])
            ?? HermesClient.exactIntValue(obj["id"])
        guard let rowId, rowId > 0 else { return nil }
        return rowId
    }

    /// Reactions persisted under `display_metadata.reactions`. Entries
    /// without an emoji or an author are skipped; anything malformed reads
    /// as none.
    static func messageReactions(fromMetadata metadata: AnyCodable?) -> [MessageReaction] {
        messageReactions(from: displayMetadataObject(metadata)?["reactions"])
    }

    /// A `MessageReaction` list as Hermes sends it (`message.react` result,
    /// `message.reaction` event, stored metadata).
    static func messageReactions(from value: AnyCodable?) -> [MessageReaction] {
        (value?.arrayValue ?? []).compactMap { entry in
            guard let object = entry.objectValue,
                  let emoji = object["emoji"]?.stringValue?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !emoji.isEmpty else { return nil }
            guard let author = object["author"]?.stringValue?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !author.isEmpty else { return nil }
            return MessageReaction(emoji: emoji, author: author, at: object["at"]?.doubleValue)
        }
    }

    /// Whether an untyped user row is a note Hermes wrote between turns:
    /// its metadata is a completion note's (`append_completion_note` stamps
    /// the completions it stands for and its admission on each; a one-way
    /// handoff note or its receipt also stamps `conduit_handoff` /
    /// `conduit_handoff_receipt` and `handoff_ref`), or its text is a cron
    /// report's or an event route's, first line and all (the plugin's HEADER).
    ///
    /// A handoff note is told by its metadata alone, never by its text: the
    /// plugin always writes that metadata on a handoff note (`work_handoff.py`),
    /// and a person's own message can quote the `[Conduit handoff …]` header.
    static func isUntypedNote(metadata: AnyCodable?, text: String?) -> Bool {
        if let object = displayMetadataObject(metadata),
           object["completion_note"]?.arrayValue != nil
            || !(object["completion_admission"]?.descriptiveStringValue ?? "").isEmpty
            || object["conduit_handoff"]?.boolValue == true
            || object["conduit_handoff_receipt"]?.boolValue == true
            || !(object["handoff_ref"]?.descriptiveStringValue ?? "").isEmpty {
            return true
        }
        guard let text else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Or an event a bot's rule brought (the plugin's event_routes headers).
        return CronBotChatReport.parse(trimmed) != nil || ConnectorEvent.parse(trimmed) != nil
    }

    /// The one-line title Hermes stamps on a background completion's
    /// `display_metadata.display_text` (Desktop's `timelineDisplayText`).
    /// Blank or non-string values degrade to nil.
    private static func timelineDisplayText(metadata: AnyCodable?) -> String? {
        guard let text = displayMetadataObject(metadata)?["display_text"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    /// Upstream persists `task_count` on `async_delegation_complete` rows so
    /// clients can phrase the completion notice. The count goes through
    /// `doubleValue` + `Int(exactly:)` so non-representable numbers (1e100,
    /// NaN, fractional) degrade to the generic notice instead of trapping
    /// normalization — malformed metadata must never fail hydration.
    private static func delegationTaskCount(metadata: AnyCodable?) -> Int? {
        guard let count = displayMetadataObject(metadata)?["task_count"]?.doubleValue,
              let taskCount = Int(exactly: count),
              taskCount > 0 else { return nil }
        return taskCount
    }

    private static func delegationCompleteNotice(metadata: AnyCodable?) -> String {
        guard let taskCount = delegationTaskCount(metadata: metadata) else {
            return AppLocalization.string("Background agent work finished", table: .connection)
        }
        return AppLocalization.string("\(taskCount) background agents finished", table: .connection)
    }

    /// Final visible text for a row Hermes tags with a known synthetic
    /// display kind. These rows are timeline events — Hermes Desktop renders
    /// canned labels for them — so the physical scaffold text is never shown
    /// unless an explicit `display_content` projection supplies better copy.
    private static func timelineNoticeContent(
        for kind: HermesDisplayKind,
        projected: String?,
        metadata: AnyCodable?,
        modelChange: (model: String, provider: String)?,
        systemNotice: String?,
        rawVisible: String
    ) -> String {
        // `projected` is non-nil only when the `display_content` field
        // exists, and its value — including an explicit empty string — is
        // authoritative: trimming an empty projection back into absence
        // would fall through to canned labels or the physical carrier,
        // which must never resurface.
        switch kind {
        case .hidden:
            // Defense in depth: hidden rows are dropped before content work.
            // Never echo the physical carrier if that invariant ever breaks.
            return AppLocalization.string("Hidden system event", table: .connection)
        case .modelSwitch:
            // An explicit projection outranks the marker-derived card text;
            // without one, the persisted marker matches Conduit's existing
            // model-change card detection and keeps that presentation. A
            // marker the card regex cannot parse is still model scaffold, so
            // it degrades to the canned label rather than rendering raw.
            if let projected {
                return projected
            }
            if let modelChange {
                return "[Model has been changed to \(modelChange.provider)/\(modelChange.model)]"
            }
            return AppLocalization.string("Model changed", table: .connection)
        case .personalitySwitch:
            // The physical marker embeds the full persona prompt; surface a
            // canned label instead, like Hermes Desktop does.
            return projected ?? AppLocalization.string("Personality changed", table: .connection)
        case .autoContinue:
            return projected ?? AppLocalization.string("Resumed interrupted turn", table: .connection)
        case .asyncDelegationComplete:
            // The localized count notice outranks Hermes' English
            // `display_text`; the title covers rows that carry no usable count.
            if let projected { return projected }
            if delegationTaskCount(metadata: metadata) == nil,
               let title = timelineDisplayText(metadata: metadata) {
                return title
            }
            return delegationCompleteNotice(metadata: metadata)
        case .processComplete:
            // A background-process completion is a self-injected turn whose
            // physical text is the whole `[IMPORTANT: …]` output wall written
            // for the model. Hermes stamps a compact title in
            // `display_text`; the canned label covers rows without one.
            return projected
                ?? timelineDisplayText(metadata: metadata)
                ?? AppLocalization.string("Background process finished", table: .connection)
        case .internalNotification:
            // The row content is the operational notice itself (wake events,
            // background completions); show it as a system notice. An
            // explicit projection — including an empty one — is authoritative
            // and rendered verbatim; the canned label is only for rows that
            // have no projection at all, and the `[System: …]` strip applies
            // only to that no-projection fallback.
            if let projected {
                return projected
            }
            let visible = systemNotice ?? rawVisible
            return visible.isEmpty ? AppLocalization.string("System notification", table: .connection) : visible
        }
    }

    // Compiled once: the normalizer runs this on every row of every page it
    // reads (issue 1721).
    private static let modelChangePattern = try? NSRegularExpression(
        pattern: #"^\s*\[?System:\s*The active model for this chat has changed to\s+(\S+)\s+via provider\s+(.+?)(?:\.\s+From this point forward\b|\.?\]\s*$|$)"#,
        options: [.caseInsensitive]
    )

    static func modelChangeActivity(fromText text: String) -> (model: String, provider: String)? {
        // Almost no row is a model change; the pattern needs "System:" after
        // optional whitespace and "[", so anything else is turned away here.
        var head = text.drop(while: \.isWhitespace)
        if head.first == "[" { head = head.dropFirst() }
        guard head.prefix(7).lowercased() == "system:",
              let expression = modelChangePattern else { return nil }

        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = expression.firstMatch(in: text, range: range),
              let modelRange = Range(match.range(at: 1), in: text),
              let providerRange = Range(match.range(at: 2), in: text) else {
            return nil
        }
        let model = String(text[modelRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        let provider = String(text[providerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty, !provider.isEmpty else { return nil }
        return (model, provider)
    }

    /// Hermes persists runtime instructions as transcript messages. They are
    /// not user prompts and should never inherit the outgoing user bubble.
    static func systemNoticeText(fromText text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "[System:"
        if trimmed.lowercased().hasPrefix(prefix.lowercased()) {
            var body = String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if body.hasSuffix("]") {
                body.removeLast()
                body = body.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return body.isEmpty ? nil : body
        }
        if isUserCorrectionInterruptionNotice(trimmed) {
            return AppLocalization.string("Response interrupted by a user correction.", table: .connection)
        }
        return nil
    }

    /// Hermes wraps a delivered steer as
    /// `[OUT-OF-BAND USER MESSAGE — …]\n<text>\n[/OUT-OF-BAND USER MESSAGE]`
    /// so the model trusts it. Returns the user's own text; anything that
    /// does not carry the marker is returned trimmed but otherwise as is.
    static func steerText(fromMarker text: String) -> String {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let opener = "[OUT-OF-BAND USER MESSAGE"
        let closer = "[/OUT-OF-BAND USER MESSAGE]"
        // The header ends at its own `]` on the first line; never scan into
        // the user's text, which may contain brackets.
        let headerLine = body.prefix(while: { $0 != "\n" })
        if body.hasPrefix(opener), let end = headerLine.firstIndex(of: "]") {
            body = String(body[body.index(after: end)...])
        }
        if body.hasSuffix(closer) {
            body = String(body.dropLast(closer.count))
        }
        return body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isUserCorrectionInterruptionNotice(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("[This response was interrupted by a user correction.]") == .orderedSame
    }

    /// Hermes persists context-compaction summaries as ordinary transcript
    /// records — usually under a conversational role, and sometimes appended
    /// to a row that still holds the genuine user prompt. They are
    /// model-context bookkeeping, not chat messages, and can be large enough
    /// to stall the Markdown pipeline when mistaken for a visible bubble.
    /// Returns the content that should remain visible, or nil when the whole
    /// record is compaction bookkeeping and must not produce a ChatMessage.
    /// Tool-result rows bypass the filter: compaction artifacts only ride
    /// conversational roles, while a tool's own output may legitimately print
    /// the delimiter text.
    private static func visibleContentRemovingCompaction(
        from obj: [String: AnyCodable],
        content: String,
        isToolResult: Bool
    ) -> String? {
        if isToolResult { return content }

        // Standalone summaries announce themselves within the first bytes.
        // Dropping them here skips the merged-delimiter search, which would
        // otherwise walk a potentially multi-megabyte payload end-to-end.
        if hasCompactionSummaryPrefix(content) { return nil }

        if let range = content.range(of: compactionSummaryDelimiter) {
            // Merged row: the genuine prompt sits before the delimiter behind
            // an optional wrapper header; the summary suffix is never shown.
            // The flag does not preempt this branch — it marks the record as
            // carrying a summary, not as lacking a genuine prompt.
            var visible = String(content[..<range.lowerBound])
            // Strip the wrapper only as a leading header — a copy the user
            // quoted mid-message belongs to their message.
            if visible.trimmingCharacters(in: .whitespacesAndNewlines)
                .hasPrefix(priorContextWrapperHeader),
                let wrapperRange = visible.range(of: priorContextWrapperHeader) {
                visible.removeSubrange(wrapperRange)
            }
            let trimmed = visible.trimmingCharacters(in: .whitespacesAndNewlines)
            // After a second compaction the retained prefix can itself be an
            // older summary rather than a genuine prompt.
            guard !trimmed.isEmpty, !hasCompactionSummaryPrefix(trimmed) else { return nil }
            return trimmed
        }

        let flaggedAsSummary = obj["_compressed_summary"]?.boolValue == true
            || obj["metadata"]?.objectValue?["_compressed_summary"]?.boolValue == true
        // Flagged with no merged form is pure bookkeeping.
        return flaggedAsSummary ? nil : content
    }

    private static let compactionSummaryDelimiter =
        "[END OF PRIOR CONTEXT — COMPACTION SUMMARY BELOW]"

    private static let priorContextWrapperHeader =
        "[PRIOR CONTEXT — for reference only; not a new message]"

    /// Hermes emits multiple generations of compaction headers, and the
    /// reload path can drop the `_compressed_summary` flag while keeping the
    /// recognizable text. Match case-insensitively like the other Hermes
    /// bracketed notices, anchored at the start of the content so ordinary
    /// discussion of "context compaction" is never mistaken for a summary.
    /// Classification reads only a bounded head: leading whitespace is
    /// skipped by index and only the next 48 characters are compared, so a
    /// multi-megabyte summary is never copied or tail-scanned to classify it.
    ///
    /// A context engine plugin can write the summary in Hermes' place:
    /// LCM-X stores its frontier as a user row of parts headed
    /// `[Session Arc Summary (d1, node 22)]` (Recent, Session Arc, Durable or
    /// Depth-N; its engine.py `_LCM_SUMMARY_PART_HEADER_RE`), with no
    /// `_compressed_summary` flag or display kind, and a compaction carries
    /// it forward as a fresh row. A row it merged with keeps its own copy,
    /// so the whole carrier is scaffolding.
    static func hasCompactionSummaryPrefix(_ content: String) -> Bool {
        var headStart = content.startIndex
        while headStart < content.endIndex, content[headStart].isWhitespace {
            headStart = content.index(after: headStart)
        }
        let head = content[headStart...].prefix(48).lowercased()
        return head.hasPrefix("[context compaction")
            || head.hasPrefix("[context summary]:")
            || head.range(of: contextEngineSummaryHeader, options: .regularExpression) != nil
    }

    private static let contextEngineSummaryHeader =
        #"^\[(recent|session arc|durable|depth-[0-9]+) summary \(d[0-9]+, node [0-9]+\)\]"#

    /// Normalizes the gateway's native clarification event into one
    /// batch-capable activity. Current Hermes sends
    /// `clarify.request { questions: [{qid, question, choices, multi_select}] }`;
    /// older shapes send one scalar `question`. The scalar form normalizes
    /// into a one-question batch so the rest of the app never branches on the
    /// wire generation. Returns nil for payloads with no request id or no
    /// answerable question — deliberately dropped, never half-presented.
    static func clarifyActivity(from payload: [String: AnyCodable]) -> ClarifyActivity? {
        // `prompt_id` first: the session authority's clarify prompt, which
        // its answer and the cached prompt name.
        let requestIDCandidates = ["prompt_id", "request_id", "requestId", "id"]
            .compactMap { payload[$0]?.stringValue }
        let requestId = requestIDCandidates
            .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !requestId.isEmpty else { return nil }

        if let rawQuestions = payload["questions"]?.arrayValue, !rawQuestions.isEmpty {
            // Preserve gateway order; drop duplicate qids — questions key the
            // UI (Identifiable ForEach) and per-question respond, so a repeat
            // qid would crash the render and make answers ambiguous.
            var questions: [ClarifyQuestion] = []
            for entry in rawQuestions {
                guard let question = clarifyQuestion(from: entry.objectValue ?? [:]) else { continue }
                if !questions.contains(where: { $0.id == question.id }) {
                    questions.append(question)
                }
            }
            if !questions.isEmpty {
                return ClarifyActivity(requestId: requestId, questions: questions)
            }
            // A `questions[]` payload where nothing survived parsing falls
            // through to the scalar shape so a hypothetical hybrid payload
            // still presents; otherwise it drops below.
        }

        // Legacy scalar shape (also the single-question form current gateways
        // still emit — it keeps the exact pre-batch payload).
        guard let question = scalarClarifyText(in: payload), !question.isEmpty else {
            return nil
        }
        let choices = clarifyChoices(from: payload)
        let multiSelect = payload["multi_select"]?.boolValue == true && !choices.isEmpty
        return ClarifyActivity(
            requestId: requestId,
            questions: [
                ClarifyQuestion(
                    id: "q0",
                    question: question,
                    choices: choices,
                    multiSelect: multiSelect,
                    // Locally minted UI identity: it must never ride the
                    // wire as question_id (real gateway batches also use
                    // q0-style ids, so the flag — not the value — decides).
                    isSyntheticID: true
                )
            ]
        )
    }

    /// One batch question. The gateway `qid` is the identity and is preserved
    /// verbatim — it is what per-question `clarify.respond` keys on. A qid-less
    /// entry has no per-question protocol address (an absent `question_id`
    /// would cancel the whole request server-side) and a question with no text
    /// is unanswerable; both are rejected deliberately.
    private static func clarifyQuestion(from object: [String: AnyCodable]) -> ClarifyQuestion? {
        let text = scalarClarifyText(in: object) ?? ""
        guard !text.isEmpty else { return nil }
        // Explicit [String] annotation: the inline literal plus a multiline
        // closure body otherwise confuses the type-checker into the wrong
        // Dictionary subscript overload.
        let qidKeys: [String] = ["qid", "question_id", "id"]
        let qidCandidates = qidKeys.compactMap { key -> String? in
            object[key]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        .filter { !$0.isEmpty }
        guard let qid = qidCandidates.first else { return nil }
        let choices = clarifyChoices(from: object)
        let multiSelect = object["multi_select"]?.boolValue == true && !choices.isEmpty
        return ClarifyQuestion(id: qid, question: text, choices: choices, multiSelect: multiSelect)
    }

    private static func scalarClarifyText(in object: [String: AnyCodable]) -> String? {
        ["question", "prompt", "text"]
            .compactMap { key in object[key].map { extractContent($0) } }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Choices accept the native string form plus the older label/value object
    /// integration; duplicates by value are dropped.
    private static func clarifyChoices(from object: [String: AnyCodable]) -> [ClarifyChoice] {
        let rawChoices = object["choices"]?.arrayValue ?? object["options"]?.arrayValue ?? []
        let choices = rawChoices.compactMap { choice -> ClarifyChoice? in
            if let text = choice.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return ClarifyChoice(label: text, value: text)
            }
            guard let choice = choice.objectValue else { return nil }
            let labelCandidates = ["label", "title", "text", "name", "value"]
                .compactMap { key in choice[key].map { extractContent($0) } }
            let label = labelCandidates
                .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let valueCandidates = ["value", "answer", "id"]
                .compactMap { key in choice[key].map { extractContent($0) } }
            let value = valueCandidates
                .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? label
            guard !label.isEmpty, !value.isEmpty else { return nil }
            return ClarifyChoice(label: label, value: value)
        }
        return choices.reduce(into: [ClarifyChoice]()) { result, choice in
            if !result.contains(where: { $0.value == choice.value }) { result.append(choice) }
        }
    }

    /// Reconstructs a clarification from the gateway's authoritative
    /// `pending_clarify` snapshot (`session.resume`): the same payload as the
    /// one-shot `clarify.request`, plus the answers locked before the client
    /// detached, keyed by `qid`. Locked answers are accepted in either wire
    /// form — the array string the app sends, or a real JSON array echo. A
    /// qid locked with null or an empty answer was left blank (skipped).
    static func pendingClarifyActivity(from payload: [String: AnyCodable]) -> ClarifyActivity? {
        guard var activity = clarifyActivity(from: payload) else { return nil }
        let answers = payload["answers"]?.objectValue ?? [:]
        guard !answers.isEmpty else { return activity }
        for index in activity.questions.indices {
            guard let raw = answers[activity.questions[index].id] else { continue }
            let answer: String?
            if raw == .null {
                answer = ""
            } else if let text = raw.stringValue {
                answer = text
            } else if let values = raw.arrayValue?.compactMap(\.stringValue) {
                answer = ClarifyQuestion.multiSelectAnswer(values)
            } else {
                answer = nil
            }
            guard let answer else { continue }
            activity.questions[index].status = .answered
            activity.questions[index].answer = answer
        }
        return activity
    }

    /// Normalizes Hermes' session-scoped command approval event. The current
    /// gateway sends `approval.request { command, description, choices }` and
    /// waits for `approval.respond { choice, session_id }` before continuing.
    static func approvalActivity(
        from payload: [String: AnyCodable],
        sessionId: String
    ) -> ApprovalActivity? {
        let normalizedSessionId = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSessionId.isEmpty else { return nil }
        // `prompt_id` first: the session authority's approval prompt, which
        // its answer and the cached prompt name.
        let requestId = ["prompt_id", "request_id", "requestId"]
            .compactMap { payload[$0]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }

        let command = ["command", "code", "text"]
            .compactMap { payload[$0]?.stringValue }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let description = ["description", "message", "prompt"]
            .compactMap { payload[$0]?.stringValue }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? AppLocalization.string("Approval required", table: .connection)
        let choices = payload["choices"]?.arrayValue?
            .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let uniqueChoices = choices.map { values in
            values.reduce(into: [String]()) { result, value in
                if !result.contains(value) { result.append(value) }
            }
        }

        return ApprovalActivity(
            sessionId: normalizedSessionId,
            requestId: requestId,
            command: command,
            description: description,
            choices: uniqueChoices?.isEmpty == true ? nil : uniqueChoices,
            allowPermanent: payload["allow_permanent"]?.boolValue != false,
            smartDenied: payload["smart_denied"]?.boolValue == true,
            status: .pending
        )
    }

    private static func collapseDuplicateInterruptCorrections(in messages: [ChatMessage]) -> [ChatMessage] {
        var collapsed: [ChatMessage] = []
        for message in messages {
            guard message.role == .user,
                  let interruption = collapsed.last,
                  interruption.role == .system,
                  isUserCorrectionInterruptionNotice(interruption.rawContent ?? interruption.content),
                  let previousUser = collapsed.dropLast().last(where: { $0.role == .user }),
                  sentText(previousUser).trimmingCharacters(in: .whitespacesAndNewlines)
                    == sentText(message).trimmingCharacters(in: .whitespacesAndNewlines) else {
                collapsed.append(message)
                continue
            }

            // Redirect persists the correction in Hermes itself. If it is an
            // exact repeat of the interrupted prompt, one visible bubble is
            // enough; retain the interruption marker and original user row.
        }
        return collapsed
    }

    /// A user prompt's visible text once `@image:` tokens, leading `@file:`
    /// references and Hermes' attached-context footer are projected out —
    /// what a persisted user row's `content` holds.
    static func visibleUserText(_ source: String) -> String {
        splitUserAttachmentReferences(source, messageId: "").content
    }

    /// The same prompt as a stored history row's `content` shows it, where a
    /// typed `[image]` line is a picture's stand-in, the text after the last
    /// one is cut (`removingTurnContext(stored:)`, #3781) and trailing
    /// stand-ins go to attachments on a row with a durable id. A row
    /// without one keeps them as text (`durable: false`).
    static func storedUserText(_ source: String, durable: Bool = true) -> String {
        splitUserAttachmentReferences(source, messageId: "", rowId: durable ? 0 : nil, stored: true).content
    }

    /// A user row's text as it was sent, where the bubble hides what a call
    /// added for Hermes (`VoicePromptText`): what tells two of a call's
    /// requests apart. Its attachments are out, as in `content`.
    static func sentText(_ message: ChatMessage) -> String {
        guard let raw = message.rawContent else { return message.content }
        // Without its files first: their lines stand ahead of a job's brief.
        let sent = resendText(raw)
        return VoicePromptText.shown(sent) == sent ? message.content : sent
    }

    /// A message's words to send again, without its files: what a call
    /// added for Hermes goes with them.
    static func resendText(_ source: String) -> String {
        splitUserAttachmentReferences(source, messageId: "", keepsVoiceText: true).content
    }

    /// The `rawContent` of a row made here showing `visibleUserText`: the
    /// words as sent when a call's text for Hermes is in them, so its echo
    /// and stored row match it.
    static func rawVoiceText(_ source: String) -> String? {
        let sent = resendText(source)
        return VoicePromptText.shown(sent) == sent ? nil : source
    }

    /// Whether a row carries what `source` does for Hermes from a call, or
    /// neither has any: two of a call's requests can show the same words.
    /// The row may be the stored one, which lost what `storedUserText` leaves
    /// out: a picture's stand-in, and the text after a typed `[image]` line,
    /// a call's with it.
    static func carriesSameVoiceText(_ message: ChatMessage, as source: String?) -> Bool {
        func carried(_ raw: String?) -> String? {
            raw.flatMap(rawVoiceText).map { resendText($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        let held = carried(message.rawContent)
        if held == carried(source) { return true }
        guard let source else { return false }
        return [0, nil].contains { rowId in
            held == carried(splitUserAttachmentReferences(source, messageId: "", rowId: rowId, stored: true).rawContent)
        }
    }

    /// The user's words inside a stored row, as a bubble shows them, and
    /// whether files came with them (WorkstreamBrief.pieces). Hermes' own
    /// stand-ins for pictures at their end count as files, as on any row
    /// with a durable id.
    static func shownWords(_ stored: String, messageId: String) -> (content: String, hasFiles: Bool) {
        let split = splitUserAttachmentReferences(stored, messageId: messageId, rowId: 0, stored: true)
        return (split.content, split.attachments?.isEmpty == false)
    }

    /// A persisted user prompt as its bubble shows it: images (`@image:`
    /// tokens) and staged files (leading `@file:` lines, how Conduit and
    /// Desktop send them) become attachments, and the context Hermes
    /// expanded for the model below the typed text is dropped, as is what a
    /// live call added to its request (`VoicePromptText`; `keepsVoiceText`
    /// leaves that). The original prompt is retained for replay/branch
    /// operations.
    private static func splitUserAttachmentReferences(
        _ source: String,
        messageId: String,
        rowId: Int? = nil,
        imageScope: TranscriptImageScope? = nil,
        stored: Bool = false,
        keepsVoiceText: Bool = false
    ) -> (content: String, rawContent: String?, attachments: [Attachment]?) {
        let typed = removingTurnContext(source, stored: stored)
        let clips = liftClipHints(typed, messageId: messageId)
        let images = splitUserImageReferences(
            clips.content,
            messageId: messageId,
            rowId: rowId,
            imageScope: imageScope
        )
        let files = splitLeadingFileReferences(
            removingContextFooter(images.content),
            messageId: messageId
        )
        // Last: a picture's stand-in, or a file's reference, can stand
        // around the text a call added.
        let content = keepsVoiceText ? files.content : VoicePromptText.shown(files.content)
        // A pathless clip line still retires the stored prompt's text: keep
        // it as the raw words `holdsClipLines` asks about (#4765).
        guard content != images.content || !clips.attachments.isEmpty || clips.content != typed else { return images }
        let attachments = files.attachments + clips.attachments + (images.attachments ?? [])
        // Without Hermes' picture stand-ins, which a branch must not replay.
        return (content, images.rawContent ?? typed, attachments.isEmpty ? nil : attachments)
    }

    /// The lines Hermes 1.0.4 writes in a user turn for an audio file or
    /// video sent as a clip (`agent/media_input.py`, and the history's
    /// projection of them in `tui_gateway/session_history.py`): one hint per
    /// clip naming its path, a video's frame group (its label, then its
    /// frames' `[screenshot]` lines), the soundtrack's marker in a saved
    /// row, and the notes naming the path when the model took it as text.
    /// None of it is the person's words.
    private static let clipHintLine = try? NSRegularExpression(
        pattern: #"^\[(?:Audio|Video) attached at: (.+?)(?: \| [^\]|]*)?\]$"#
    )
    private static let clipNoteLine = try? NSRegularExpression(
        pattern: #"^\[The user attached (?:an audio file|a video) at: (.+)\]$"#
    )
    private static let inboundClipNoteLine = try? NSRegularExpression(
        pattern: #"^\[The user sent (?:an audio file|a video) attachment: '.*?'\. It is saved at: (.+?)\. Its content is not inlined here\..*\]$"#
    )

    private static func clipPath(_ line: String) -> String? {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        for expression in [clipHintLine, clipNoteLine, inboundClipNoteLine] {
            if let match = expression?.firstMatch(in: line, range: range),
               let path = Range(match.range(at: 1), in: line) {
                let value = line[path].trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    /// A user turn's clips as attachments (a sent file's chip, which plays
    /// them), and its text without the lines above, as Hermes Desktop lifts
    /// them (`liftMediaHints`). Text without clips comes back as it is.
    /// Whether a stored turn holds any of Hermes' clip lines (a hint, a
    /// video's frame group, the soundtrack's marker, a text-mode note):
    /// more than the person's words.
    static func holdsClipLines(_ text: String) -> Bool {
        liftClipHints(text, messageId: "").content != text
    }

    static func liftClipHints(
        _ text: String,
        messageId: String
    ) -> (content: String, attachments: [Attachment]) {
        guard text.contains(" attached at: ") || text.contains("[Video frames from ")
                || text.contains("[The user attached a") || text.contains("[The user sent a")
                || text.contains("[audio omitted: ") else {
            return (text, [])
        }
        var paths: [String] = []
        var kept: [String] = []
        var inFrameGroup = false
        let lines = text.components(separatedBy: "\n")
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let path = clipPath(trimmed) {
                paths.append(path)
                continue
            }
            if trimmed.hasPrefix("[Video frames from "), trimmed.hasSuffix("]") {
                inFrameGroup = true
                continue
            }
            if trimmed == "[audio omitted: not kept in saved history]" { continue }
            if inFrameGroup, isStoredPictureLine(trimmed) || trimmed == inlineImageMarker { continue }
            inFrameGroup = false
            kept.append(line)
        }
        guard !paths.isEmpty || kept.count != lines.count else { return (text, []) }
        var content = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        // A clip sent without words gets Hermes' own caption.
        if !paths.isEmpty, content == "What's in this attachment?" { content = "" }
        let attachments = paths.enumerated().map { index, path in
            let url = URL(fileURLWithPath: path)
            let type = url.pathExtension.isEmpty ? nil : UTType(filenameExtension: url.pathExtension)
            return Attachment(
                id: "\(messageId)-gateway-clip-\(index)",
                name: url.lastPathComponent.isEmpty
                    ? AppLocalization.string("Attached file", table: .connection) : url.lastPathComponent,
                uri: path,
                mimeType: AttachmentTypePolicy.mimeType(for: type),
                kind: AttachmentTypePolicy.kind(for: type)
            )
        }
        return (content, attachments)
    }

    /// A prompt kept as parts (text, then its pictures) without the text
    /// part Hermes adds after the pictures for the model: that turn's
    /// recalled memory and plugin notes (Hermes #71998).
    static func droppingTurnContextPart(_ content: AnyCodable) -> AnyCodable {
        guard case .array(let parts) = content,
              let lastPicture = parts.lastIndex(where: { $0.objectValue.map(isInlineImagePart) ?? false }),
              lastPicture < parts.count - 1 else { return content }
        return .array(Array(parts[...lastPicture]))
    }

    /// Hermes' own fence around recalled memory (`agent/memory_context.py`),
    /// to the end of the text when its closing tag was cut off.
    private static let memoryContextFence = try? NSRegularExpression(
        pattern: #"<\s*memory-context\s*>[\s\S]*?(?:<\s*/\s*memory-context\s*>|\z)"#,
        options: [.caseInsensitive]
    )

    /// One line Hermes writes in a stored prompt for each picture it held
    /// as a part (`agent/session_persistence.py` `_image_marker`).
    private static let storedPictureLine = try? NSRegularExpression(
        pattern: #"^[ \t]*\[screenshot(?: detail=(?:low|high|auto))?\][ \t]*$"#
    )

    static func isStoredPictureLine(_ line: String) -> Bool {
        guard let storedPictureLine else { return false }
        return storedPictureLine.firstMatch(in: line, range: NSRange(line.startIndex..<line.endIndex, in: line)) != nil
    }

    /// A history row read with `inline_images=false` has `[image]` for each
    /// picture instead (`tui_gateway/session_history.py`), and joins the
    /// part after a picture straight onto it, with no line break.
    /// Punctuation right after it reads as the person's own words
    /// (`[image]: a diagram`, `[image]'s`, `[image](…)`, `[image]—`,
    /// `[image]-`, `[image]…`, `[image]“…”`), so that stays joined (issue 3783). A bracket doesn't:
    /// a plugin's note (`[Conduit: …]`) is what Hermes glues on.
    private static let gluedPicture = try? NSRegularExpression(
        pattern: #"^([ \t]*\[image\])(?=[^\s:;,.!?()…'’‘"”“—–-])"#,
        options: [.anchorsMatchLines]
    )

    private static func isPictureLine(_ line: String, stored: Bool) -> Bool {
        isStoredPictureLine(line) || (stored && line == inlineImageMarker)
    }

    /// A prompt without the context Hermes added for the model on that turn:
    /// recalled memory (`<memory-context>`) and plugins' `pre_llm_call`
    /// notes. On a turn with a picture Hermes adds them as one more text
    /// part after the pictures, and the stored row keeps it (Hermes #71998),
    /// flattened to the text after the pictures' `[screenshot]` lines. The
    /// bubble shows only what the user wrote, as a text turn's does (its
    /// context rides in `api_content`, never in `content`).
    static func removingTurnContext(_ text: String, stored: Bool = false) -> String {
        guard text.contains("[screenshot") || (stored && text.contains(inlineImageMarker))
                || text.range(of: "memory-context", options: .caseInsensitive) != nil else {
            return text
        }
        var visible = text
        // The memory fence goes first, so a marker quoted inside it can't
        // move the cut and leave a plugin note showing.
        if let memoryContextFence {
            visible = memoryContextFence.stringByReplacingMatches(
                in: visible,
                range: NSRange(visible.startIndex..<visible.endIndex, in: visible),
                withTemplate: ""
            )
        }
        if stored, let gluedPicture {
            visible = gluedPicture.stringByReplacingMatches(
                in: visible,
                range: NSRange(visible.startIndex..<visible.endIndex, in: visible),
                withTemplate: "$1\n"
            )
        }
        var lines = visible.components(separatedBy: "\n")
        if let lastPicture = lines.lastIndex(where: { isPictureLine($0.trimmingCharacters(in: .whitespacesAndNewlines), stored: stored) }),
           lastPicture < lines.count - 1 {
            lines.removeSubrange((lastPicture + 1)...)
        }
        visible = lines.joined(separator: "\n")
        return visible == text ? text : visible.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Hermes appends what it expanded for `@file:`/`@url:` references below
    /// the typed text ("--- Context Warnings ---", "--- Attached Context ---").
    /// That is for the model; like Desktop, the bubble shows only the text.
    /// Hermes only adds the footer to a prompt holding a reference, so a
    /// heading typed in a message without one stays.
    static func removingContextFooter(_ text: String) -> String {
        guard let footer = text.range(
            of: #"(?:^|\n)--- (?:Context Warnings|Attached Context) ---[ \t]*(?:\r?\n|$)"#,
            options: .regularExpression
        ) else { return text }
        let visible = String(text[..<footer.lowerBound])
        // Hermes' reference shapes (`context_references.REFERENCE_PATTERN`
        // and its plugin fallback): `@diff`, `@staged`, or `@kind:value`.
        guard visible.range(
            of: #"(?<![\w/])@(?:diff\b|staged\b|[A-Za-z][A-Za-z0-9_-]*:\S)"#,
            options: .regularExpression
        ) != nil else { return text }
        return visible.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One whole line holding one `@file:` reference, its value quoted the
    /// way Hermes quotes one (`format_reference_value`) or bare.
    private static let fileReferenceLine = try? NSRegularExpression(
        pattern: #"^@file:(?:`([^`\r\n]+)`|"([^"\r\n]+)"|'([^'\r\n]+)'|(\S+))$"#
    )

    /// The run of `@file:` lines a prompt opens with becomes document
    /// attachments; a reference typed inside the text stays where it is.
    static func splitLeadingFileReferences(
        _ text: String,
        messageId: String
    ) -> (content: String, attachments: [Attachment]) {
        guard let expression = fileReferenceLine else { return (text, []) }
        var lines = text.components(separatedBy: "\n")
        var paths: [String] = []
        while let first = lines.first {
            let line = first.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = expression.firstMatch(in: line, range: range) else { break }
            var path: String?
            for group in 1..<match.numberOfRanges {
                if let valueRange = Range(match.range(at: group), in: line) {
                    path = String(line[valueRange])
                    break
                }
            }
            guard let path, !path.isEmpty else { break }
            paths.append(path)
            lines.removeFirst()
        }
        guard !paths.isEmpty else { return (text, []) }
        let content = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = paths.enumerated().map { index, path in
            let url = URL(fileURLWithPath: path)
            let name = url.lastPathComponent
            let type = url.pathExtension.isEmpty ? nil : UTType(filenameExtension: url.pathExtension)
            return Attachment(
                id: "\(messageId)-gateway-file-\(index)",
                name: name.isEmpty ? AppLocalization.string("Attached file", table: .connection) : name,
                uri: path,
                mimeType: AttachmentTypePolicy.mimeType(for: type),
                kind: AttachmentTypePolicy.kind(for: type)
            )
        }
        return (content, attachments)
    }

    /// `@image:` tokens, quoted the way Hermes quotes one
    /// (`format_reference_value`) or bare.
    private static let imageReferencePattern = try? NSRegularExpression(
        pattern: #"@image:(?:`([^`\r\n]+)`|"([^"\r\n]+)"|'([^'\r\n]+)'|([^\s]+))"#
    )

    /// The gateway's note for a picture that came in through a chat
    /// platform or a bot (`agent/image_routing.py`).
    private static let imageHintPattern = try? NSRegularExpression(
        pattern: #"\[Image attached at: ([^\n\]]+)\]"#
    )

    /// The caption the gateway writes when a picture arrives without one.
    private static let defaultImageCaption = "What do you see in this image?"

    /// What Hermes saved in place of a picture before hermes-agent d0f5ef7041
    /// (v0.21): the model-only description vision wrote for it, then where
    /// the file is. tui_gateway (`_enrich_with_attached_images`) and the
    /// chat platform gateway (`_enrich_message_with_vision`) word it
    /// differently, and each has a wording for a failed analysis. Group 1 is
    /// the description when there is one, the last group the path.
    private static let visionEnrichmentPatterns: [NSRegularExpression] = [
        #"\[The user attached an image:\r?\n(.*?)\]\r?\n\[You can examine it with vision_analyze using image_url: ([^\]\r\n]+)\]"#,
        #"\[The user attached an image but analysis failed\.\]\r?\n\[You can examine it with vision_analyze using image_url: ([^\]\r\n]+)\]"#,
        #"\[The user sent an image~ Here's what I can see:\r?\n(.*?)\]\r?\n\[If you need a closer look, use vision_analyze with image_url: (\S+) ~\]"#,
        #"\[The user sent an image but [^\[\]]*? with vision_analyze using image_url: ([^\]\r\n]+)\]"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.dotMatchesLineSeparators]) }

    /// What Hermes puts in place of each picture it leaves out of a
    /// transcript read with `inline_images=false` (#652).
    static let inlineImageMarker = "[image]"

    private static let inlineImagePartTypes: Set<String> = ["image_url", "input_image", "image"]

    /// A content part carrying a picture (OpenAI `image_url`/`input_image`,
    /// Anthropic or MCP `image`), as opposed to some other object whose
    /// `type` happens to say image.
    static func isInlineImagePart(_ part: [String: AnyCodable]) -> Bool {
        guard let type = part["type"]?.stringValue, inlineImagePartTypes.contains(type) else { return false }
        return ["image_url", "image", "source", "data", "file_id"].contains { part[$0] != nil }
    }

    /// Splits Hermes' trailing picture stand-ins (`[image]`, and the
    /// `[screenshot]` lines a stored prompt keeps) off a persisted prompt.
    /// Hermes appends one line per picture after the text, so only a
    /// trailing run counts and a typed "[image]" inside the text stays. A
    /// bare `data:image/…` line (a gateway that writes pictures out as text)
    /// counts as one too and is never shown.
    static func trailingInlineImageMarkers(_ text: String) -> (text: String, count: Int) {
        guard text.contains(inlineImageMarker) || text.contains("[screenshot") || text.contains("data:image/") else {
            return (text, 0)
        }
        var lines = text.components(separatedBy: "\n")
        var count = 0
        while let last = lines.last {
            let line = last.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty {
                lines.removeLast()
            } else if line == inlineImageMarker || isStoredPictureLine(line)
                        || (line.hasPrefix("data:image/") && line.contains(";base64,") && !line.contains(" ")) {
                lines.removeLast()
                count += 1
            } else {
                break
            }
        }
        guard count > 0 else { return (text, 0) }
        return (lines.joined(separator: "\n"), count)
    }

    /// The pictures stored inside persisted row `rowId`, in order, as data
    /// URLs (nil for one that is not a data URL). `rows` comes from a read
    /// that keeps pictures inline.
    static func inlineImageDataURLs(inRows rows: [Any], rowId: Int) -> [String?] {
        for raw in rows {
            guard let envelope = AnyCodable.from(raw).objectValue else { continue }
            let nested = envelope["message"]?.objectValue ?? envelope["payload"]?.objectValue ?? [:]
            let obj = envelope.merging(nested) { _, nestedValue in nestedValue }
            guard durableRowId(in: obj) == rowId else { continue }
            var urls: [String?] = []
            for part in obj["content"]?.arrayValue ?? [] {
                guard let object = part.objectValue, isInlineImagePart(object) else { continue }
                urls.append(inlineImageDataURL(in: object))
            }
            return urls
        }
        return []
    }

    private static func inlineImageDataURL(in part: [String: AnyCodable]) -> String? {
        let url = part["image_url"]?.objectValue?["url"]?.stringValue
            ?? part["image_url"]?.stringValue
            ?? part["url"]?.stringValue
        if let url {
            return url.lowercased().hasPrefix("data:image/") ? url : nil
        }
        // Anthropic `source` block, or an MCP image (`data` + `mimeType`).
        let source = part["source"]?.objectValue
        let media = source?["media_type"]?.stringValue ?? part["mimeType"]?.stringValue ?? part["media_type"]?.stringValue
        let data = source?["data"]?.stringValue ?? part["data"]?.stringValue
        guard let media, media.lowercased().hasPrefix("image/"), let data, !data.isEmpty else { return nil }
        return "data:\(media);base64,\(data)"
    }

    /// Desktop persists uploaded images as `@image:/gateway/path/file.ext`
    /// tokens in the user prompt, and the gateway notes a picture that came
    /// in through a chat platform as `[Image attached at: /path]`. Both
    /// become Conduit's regular attachments so resumed cross-client sessions
    /// keep their previews.
    ///
    /// A persisted row (`rowId`) also ends with one `[image]` stand-in per
    /// picture Hermes stored inside it (#652). Each pairs, in order, with
    /// the picture the prompt names a file for, as its fallback when that
    /// file is gone, or becomes an attachment of its own. The prompt is
    /// retained, without the stand-ins, for replay/branch operations.
    private static func splitUserImageReferences(
        _ source: String,
        messageId: String,
        rowId: Int? = nil,
        imageScope: TranscriptImageScope? = nil
    ) -> (content: String, rawContent: String?, attachments: [Attachment]?) {
        let markers = rowId == nil ? (text: source, count: 0) : trailingInlineImageMarkers(source)
        let body = markers.text
        let fullRange = NSRange(body.startIndex..<body.endIndex, in: body)

        var references: [(range: NSRange, path: String, description: String?)] = []
        var foundHint = false
        for expression in visionEnrichmentPatterns {
            for match in expression.matches(in: body, range: fullRange) {
                guard let pathRange = Range(match.range(at: match.numberOfRanges - 1), in: body) else { continue }
                let path = String(body[pathRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !path.isEmpty else { continue }
                var description: String?
                if match.numberOfRanges > 2, let range = Range(match.range(at: 1), in: body) {
                    let text = String(body[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                    description = text.isEmpty ? nil : text
                }
                references.append((match.range, path, description))
            }
        }
        for (expression, isHint) in [(imageReferencePattern, false), (imageHintPattern, true)] {
            guard let expression else { continue }
            for match in expression.matches(in: body, range: fullRange) {
                for group in 1..<match.numberOfRanges {
                    let range = match.range(at: group)
                    guard range.location != NSNotFound,
                          let swiftRange = Range(range, in: body) else { continue }
                    let path = String(body[swiftRange])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !path.isEmpty {
                        references.append((match.range, path, nil))
                        foundHint = foundHint || isHint
                    }
                    break
                }
            }
        }
        guard !references.isEmpty || markers.count > 0 else { return (source, nil, nil) }
        references.sort { $0.range.location < $1.range.location }

        var visibleContent = body
        for reference in references.reversed() {
            guard let range = Range(reference.range, in: visibleContent) else { continue }
            visibleContent.removeSubrange(range)
        }
        visibleContent = visibleContent
            .replacingOccurrences(
                of: #"[ \t]+\r?\n"#,
                with: "\n",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: #"(?:\r?\n){3,}"#,
                with: "\n\n",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if foundHint, visibleContent == defaultImageCaption {
            visibleContent = ""
        }

        // One picture named twice (its description and an `@image:` token)
        // is one attachment, carrying the description.
        var pictures: [(path: String, description: String?)] = []
        for reference in references {
            if let index = pictures.firstIndex(where: { $0.path == reference.path }) {
                pictures[index].description = pictures[index].description ?? reference.description
            } else {
                pictures.append((reference.path, reference.description))
            }
        }
        let paths = pictures.map(\.path)
        let attachments = (0..<max(paths.count, markers.count)).map { index -> Attachment in
            let path = index < paths.count ? paths[index] : nil
            let name = path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
            var inlineImage: InlineImageRef?
            if index < markers.count, let rowId, let imageScope {
                inlineImage = InlineImageRef(
                    sessionId: imageScope.sessionId,
                    profile: imageScope.profile,
                    rowId: rowId,
                    index: index
                )
            }
            return Attachment(
                id: "\(messageId)-gateway-image-\(index)",
                name: name.isEmpty ? AppLocalization.string("Attached image", table: .connection) : name,
                uri: path ?? "",
                mimeType: path.flatMap { imageMimeType(for: $0) },
                kind: .image,
                inlineImage: inlineImage,
                imageDescription: index < pictures.count ? pictures[index].description : nil
            )
        }
        return (visibleContent, body, attachments)
    }

    private static func imageMimeType(for path: String) -> String? {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "bmp": return "image/bmp"
        case "tif", "tiff": return "image/tiff"
        default: return nil
        }
    }

    /// `allowUnprefixedSummary` is for the `review.summary` STREAM event only:
    /// like Hermes Desktop, any non-empty summary there is a memory write
    /// worth a row. Persisted system rows keep requiring the
    /// "💾 Self-improvement review:" prose, or every `[System: …]` notice
    /// would render as a review card.
    static func reviewActivity(
        from payload: [String: AnyCodable],
        eventSessionId: String?,
        allowUnprefixedSummary: Bool = false
    ) -> ReviewActivity? {
        let text = extractContent(payload["text"] ?? payload["content"] ?? .null)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let activity = reviewActivity(fromText: text)
            ?? (allowUnprefixedSummary ? plainReviewActivity(fromText: text) : nil) else {
            return nil
        }

        var details = activity.details ?? []
        for key in ["details", "transcript", "messages", "output"] {
            guard let value = payload[key], value != .null else { continue }
            if key == "details", let values = value.arrayValue {
                details += values.map(extractContent).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            } else {
                let valueText = extractContent(value).trimmingCharacters(in: .whitespacesAndNewlines)
                if !valueText.isEmpty { details.append(valueText) }
            }
        }
        let fullSessionId = ["review_session_id", "reviewSessionId", "child_session_id", "childSessionId", "maintenance_session_id"]
            .compactMap { payload[$0]?.stringValue }
            .first { !$0.isEmpty && $0 != eventSessionId }
        let uniqueDetails = details.reduce(into: [String]()) { result, detail in
            if !result.contains(detail) { result.append(detail) }
        }
        return ReviewActivity(
            summary: activity.summary,
            details: uniqueDetails.isEmpty ? nil : uniqueDetails,
            fullSessionId: fullSessionId
        )
    }

    private static func plainReviewActivity(fromText text: String) -> ReviewActivity? {
        // Desktop strips the leading glyph (the row draws its own).
        let summary = String(text.drop { !$0.isLetter && !$0.isNumber })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return nil }
        return ReviewActivity(summary: summary, details: nil, fullSessionId: nil)
    }

    /// Hermes writes a review's summary in English. The fixed ones ("Memory
    /// updated", "User profile updated", joined by " · ") read in the app's
    /// language, each category once; anything else, like a skill's name,
    /// stays as Hermes wrote it. Applied where the card is drawn, never at
    /// parse time: the saved review keeps Hermes' words, so its dedupe
    /// against the transcript holds and it follows a language change.
    static func localizedReviewSummary(_ summary: String) -> String {
        // Empty pieces (a stray " · ", whose halves split as "·" bits) and a
        // closing period don't keep a fixed summary in English.
        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·.!"))
        let parts = summary.components(separatedBy: " · ")
            .map { $0.trimmingCharacters(in: edges) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return summary }
        let labels = parts.map { part -> String? in
            switch part.lowercased() {
            case "memory updated": return AppLocalization.string("Memory")
            case "user profile updated": return AppLocalization.string("User profile", table: .connection)
            case "skill updated": return AppLocalization.string("Skill", table: .connection)
            default: return nil
            }
        }
        guard !labels.contains(nil) else { return summary }
        // Each category keeps its own line, once, in Hermes' order, so a
        // profile and a skill update never read as a memory change.
        var seen = Set<String>()
        return labels.compactMap { $0 }
            .filter { seen.insert($0).inserted }
            .map { AppLocalization.string("\($0) updated", table: .connection) }
            .joined(separator: " · ")
    }

    static func reviewActivity(fromText text: String) -> ReviewActivity? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "💾 Self-improvement review:"
        guard trimmed.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
        let body = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        let parts = body.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let details = parts.filter { part in ["➕", "✏️", "➖"].contains { part.contains($0) } }
        guard !details.isEmpty else { return ReviewActivity(summary: body, details: nil, fullSessionId: nil) }
        let labels = Set(details.compactMap { detail -> String? in
            let lower = detail.lowercased()
            if lower.hasPrefix("user profile") { return AppLocalization.string("User profile", table: .connection) }
            if lower.hasPrefix("memory") { return AppLocalization.string("Memory") }
            if lower.hasPrefix("skill") { return AppLocalization.string("Skill", table: .connection) }
            return nil
        })
        let summary: String
        if labels.count == 1, let label = labels.first { summary = AppLocalization.string("\(label) updated", table: .connection) }
        else if labels.count > 1 { summary = AppLocalization.string("Memory and skills updated", table: .connection) }
        else { summary = AppLocalization.string("Self-improvement updates saved", table: .connection) }
        return ReviewActivity(summary: summary, details: details, fullSessionId: nil)
    }

    /// Keep ordinary fragments joined as before. For a clip turn preserve the
    /// line boundaries used by the rewind snapshot so Edit sees the same hints.
    private static func extractUserContent(_ value: AnyCodable) -> String {
        guard case .array(let parts) = value, parts.count > 1 else { return extractContent(value) }
        var result = ""
        var afterClip = false
        var frames = false
        for part in parts {
            let fragment = extractContent(part)
            guard !fragment.isEmpty else { continue }
            // One part may start or end mid-word, or contain one of several
            // consecutive screenshot markers belonging to a video.
            for (index, line) in fragment.components(separatedBy: "\n").enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                let picture = frames && (isStoredPictureLine(trimmed) || trimmed == inlineImageMarker)
                let clip = picture || holdsClipLines(line)
                if index > 0 || ((clip || afterClip) && !result.isEmpty && !result.hasSuffix("\n") && !line.isEmpty) {
                    result += "\n"
                }
                result += line
                if !trimmed.isEmpty {
                    frames = picture || (trimmed.hasPrefix("[Video frames from ") && trimmed.hasSuffix("]"))
                }
                afterClip = clip
            }
        }
        return result
    }

    private static func extractContent(_ value: AnyCodable) -> String {
        switch value {
        case .null: return ""
        case .string(let s): return s
        case .array(let arr): return arr.map { extractContent($0) }.joined()
        case .object(let obj):
            if let text = obj["text"] { return extractContent(text) }
            if let content = obj["content"] { return extractContent(content) }
            // A picture stored inside the message: the same stand-in Hermes
            // writes for it with `inline_images=false`, never its base64 as
            // JSON text.
            if isInlineImagePart(obj) { return "\n" + inlineImageMarker }
            if let data = try? JSONSerialization.data(withJSONObject: obj.mapValues { $0.anyValue }, options: .prettyPrinted),
               let str = String(data: data, encoding: .utf8) {
                return str
            }
            return ""
        default: return ""
        }
    }

    private static func extractToolOutput(_ obj: [String: AnyCodable]) -> String {
        let keys = ["result", "output", "tool_result", "response", "data", "stdout", "content", "text"]
        var parts: [String] = []
        for key in keys {
            if let val = obj[key], val != .null {
                let text = extractContent(val)
                if !text.isEmpty { parts.append(text) }
            }
        }
        return parts.joined(separator: "\n")
    }

    private static func extractToolContext(_ obj: [String: AnyCodable]) -> String? {
        guard let context = obj["context"] else { return nil }
        let value = extractContent(context).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func extractToolCalls(_ obj: [String: AnyCodable]) -> [ToolActivity] {
        let calls = obj["tool_calls"]?.arrayValue
            ?? obj["tools"]?.arrayValue
            ?? []
        return calls.map { call in
            let cobj = call.objectValue ?? [:]
            let fn = cobj["function"]?.objectValue ?? cobj
            let input = cobj["input"]?.objectValue ?? [:]
            let output = extractToolOutput(cobj)
            let name = firstNonEmptyString([
                cobj["name"], cobj["tool_name"], fn["name"], input["name"]
            ]) ?? AppLocalization.string("Tool")
            let arguments: String? = {
                let raw = fn["arguments"] ?? cobj["input"] ?? cobj["arguments"] ?? cobj["args"] ?? cobj["command"] ?? cobj["code"] ?? .null
                let s = raw.descriptiveStringValue ?? extractContent(raw)
                return s.isEmpty ? nil : s
            }()
            // A deferred tool's call is saved as Tool Search's `tool_call`
            // wrapper: show the tool it ran, as the live events do.
            let bridged = ToolSearchBridge.isWrapper(name) ? ToolSearchBridge.underlyingCall(arguments) : nil
            return ToolActivity(
                id: firstNonEmptyString([cobj["id"], cobj["tool_call_id"], cobj["call_id"]]),
                name: bridged?.name ?? name,
                input: bridged == nil ? arguments : bridged?.arguments,
                output: output.isEmpty ? nil : output,
                status: .complete
            )
        }
    }

    private static func extractToolName(_ obj: [String: AnyCodable]) -> String? {
        let tool = obj["tool"]?.objectValue ?? [:]
        let function = obj["function"]?.objectValue ?? [:]
        let input = obj["input"]?.objectValue ?? [:]
        return firstNonEmptyString([
            obj["tool_name"], obj["name"], function["name"], tool["name"], input["name"]
        ])
    }

    private static func firstNonEmptyString(_ values: [AnyCodable?]) -> String? {
        for value in values {
            guard let text = value?.stringValue ?? value?.descriptiveStringValue else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    private static func extractAuthor(_ obj: [String: AnyCodable]) -> String? {
        let meta = obj["metadata"]?.objectValue ?? [:]
        let candidates = [obj["profile"], obj["profile_name"], obj["author"], obj["sender"], obj["agent_name"], obj["agent"], meta["profile"], meta["profile_name"], meta["author"]]
        for candidate in candidates {
            if let s = candidate?.stringValue, !s.trimmingCharacters(in: .whitespaces).isEmpty {
                return s
            }
        }
        return nil
    }

    private static func extractTimestamp(_ obj: [String: AnyCodable]) -> String {
        let meta = obj["metadata"]?.objectValue ?? obj["meta"]?.objectValue ?? [:]
        let candidates = [
            obj["timestamp"], obj["timestamp_ms"], obj["timestampMs"], obj["created_at"], obj["createdAt"], obj["created"], obj["created_ms"], obj["createdMs"], obj["time"], obj["ts"], obj["date"], obj["datetime"],
            obj["updated_at"], obj["updatedAt"], obj["sent_at"], obj["sentAt"], obj["last_active"], obj["lastActive"],
            meta["timestamp"], meta["timestamp_ms"], meta["timestampMs"], meta["created_at"], meta["createdAt"], meta["created"], meta["created_ms"], meta["createdMs"], meta["time"], meta["ts"], meta["date"], meta["datetime"],
            meta["updated_at"], meta["updatedAt"], meta["sent_at"], meta["sentAt"], meta["last_active"], meta["lastActive"]
        ]
        for candidate in candidates {
            if candidate == nil || candidate == .null { continue }
            if let s = candidate?.stringValue { return s }
            if let n = candidate?.doubleValue { return String(n) }
        }
        return ""
    }

    /// A tool result's own timing, when Hermes sends one: seconds in
    /// `duration` or `elapsed`, milliseconds in `duration_ms`.
    private static func toolDuration(in obj: [String: AnyCodable]) -> TimeInterval? {
        let meta = obj["metadata"]?.objectValue ?? obj["meta"]?.objectValue ?? [:]
        for source in [obj, meta] {
            if let ms = source["duration_ms"]?.doubleValue, ms >= 0 { return ms / 1_000 }
            if let seconds = (source["duration"] ?? source["elapsed"])?.doubleValue, seconds >= 0 { return seconds }
        }
        return nil
    }

    /// Whether a thought says anything: a provider can send only whitespace
    /// as one (issue 5455).
    static func hasWords(_ thought: String) -> Bool {
        thought.contains { !$0.isWhitespace }
    }

    private static func isDuplicateReasoning(_ reasoning: String, _ content: String) -> Bool {
        let normR = reasoning.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .whitespaces).joined()
        let normC = content.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .whitespaces).joined()
        guard !normR.isEmpty, !normC.isEmpty else { return false }
        if normR == normC { return true }
        let shortest = min(normR.count, normC.count)
        return shortest >= 80 && (normR.hasPrefix(normC) || normC.hasPrefix(normR))
    }
}


extension Notification.Name {
    /// A `display.*` event (Bot Screen) on a client's socket: `type` and
    /// `payload` in userInfo, the client as the object.
    static let hermesDisplayEvent = Notification.Name("ConduitHermesDisplayEvent")
    /// A Bot Screen install asks for the host's sudo password: `request_id`
    /// and `profile_key`.
    static let hermesDisplaySudo = Notification.Name("ConduitHermesDisplaySudo")
    /// The gateway withdrew a server request (`request_id`).
    static let hermesDisplaySudoCancelled = Notification.Name("ConduitHermesDisplaySudoCancelled")
}

/// Where a chat's events stood when Conduit last saw them on a dashboard:
/// Hermes' event epoch (one per gateway process) and the newest `seq`.
struct ReplayCursor: Equatable {
    var epoch: String
    var sequence: Int
}

/// The replay cursors of every dashboard's chats, for the next socket's
/// reconnect replay (`HermesClient.sendReconnectReplay`). In memory: a
/// relaunch opens its chats as new, and a gateway restart changes the
/// epoch, which Hermes answers with a full open.
@MainActor
final class ReplayCursors {
    static let shared = ReplayCursors()
    /// Enough for every chat a person opens in a day; past it the oldest go.
    static let capacity = 256

    /// One cursor per chat, shared by every id the chat answered to (the
    /// id asked for, the runtime id its events carry, the stored id a later
    /// return resumes by), so an event moves it for all of them.
    private var cursors: [Int: ReplayCursor] = [:]
    private var members: [Int: Set<String>] = [:]
    private var groupOf: [String: Int] = [:]
    private var order: [Int] = []
    private var nextGroup = 0

    private static func key(_ dashboard: String, _ session: String) -> String { dashboard + "\n" + session }

    func cursor(dashboard: String, session: String) -> ReplayCursor? {
        groupOf[Self.key(dashboard, session)].flatMap { cursors[$0] }
    }

    func note(_ cursor: ReplayCursor, dashboard: String, session: String) {
        note(cursor, dashboard: dashboard, sessions: [session])
    }

    /// A resume's cursor replaces what was kept: it is the server's own
    /// word, for every id it answered for, unless an event of the same
    /// epoch already moved it further.
    func note(_ cursor: ReplayCursor, dashboard: String, sessions: Set<String>) {
        let keys = Set(sessions.filter { !$0.isEmpty }.map { Self.key(dashboard, $0) })
        guard !keys.isEmpty else { return }
        let group: Int
        if let kept = keys.compactMap({ groupOf[$0] }).first {
            group = kept
        } else {
            group = nextGroup
            nextGroup += 1
            order.append(group)
        }
        for key in keys {
            if let other = groupOf[key], other != group { leave(key, group: other) }
            groupOf[key] = group
        }
        members[group, default: []].formUnion(keys)
        // Within one epoch an event read while the resume's answer waited
        // to be taken in may already have moved it past the snapshot.
        if let kept = cursors[group], kept.epoch == cursor.epoch, kept.sequence > cursor.sequence {
            // Keeps the newer sequence.
        } else {
            cursors[group] = cursor
        }
        touch(group)
        while order.count > Self.capacity { drop(order.removeFirst()) }
    }

    /// An event moves a kept cursor forward, never back.
    func advance(to sequence: Int, dashboard: String, session: String) {
        guard let group = groupOf[Self.key(dashboard, session)], var cursor = cursors[group],
              sequence > cursor.sequence else { return }
        cursor.sequence = sequence
        cursors[group] = cursor
        touch(group)
    }

    /// The chat used last goes last, so the one past the capacity is the
    /// one used longest ago.
    private func touch(_ group: Int) {
        guard order.last != group, let index = order.firstIndex(of: group) else { return }
        order.remove(at: index)
        order.append(group)
    }

    private func leave(_ key: String, group: Int) {
        members[group]?.remove(key)
        if members[group]?.isEmpty == true {
            order.removeAll { $0 == group }
            drop(group)
        }
    }

    private func drop(_ group: Int) {
        for key in members.removeValue(forKey: group) ?? [] where groupOf[key] == group {
            groupOf.removeValue(forKey: key)
        }
        cursors.removeValue(forKey: group)
    }

    func removeAll() {
        cursors.removeAll()
        members.removeAll()
        groupOf.removeAll()
        order.removeAll()
    }
}
