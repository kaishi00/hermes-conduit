//
//  WatchAudioBridgeWire.swift
//  Conduit and the Conduit Watch app
//
//  A Watch call to GPT-Live through the Hermes host's audio bridge
//  (designs/apple-watch-gpt-live.md). GPT-Live on a ChatGPT subscription
//  speaks WebRTC only, which watchOS doesn't have, so the conduit_push
//  plugin holds the call and the Watch streams to it over one WebSocket
//  through the push relay: /v1/watch-audio/{grant}/watch, with the
//  grant's relay key as the bearer.
//
//  Each connection opens with a hello in clear, [4][stream id 16][version],
//  then everything is sealed: [type][counter 8 BE][ChaCha20-Poly1305 ct],
//  type 1 audio (PCM16LE mono), 2 engine event (the engine's own JSON
//  text), 3 control (JSON). The keys come from the grant's 32-byte root
//  by HKDF-SHA256, one per direction and stream; the nonce is 4 zero
//  bytes and the counter, which starts at 0 and must rise. The relay's
//  own notices are [0, n] in clear.
//
//  The sealing mirrors conduit_push's dashboard/api/watch_audio.py, checked
//  by shared test vectors.
//

import CryptoKit
import Foundation

enum WatchAudioBridgeWire {
    static let version: UInt8 = 1
    static let helloType: UInt8 = 4
    /// The engines the bridge runs. Gemini stays direct.
    static let gptLive = "gpt_live"
    static let grok = "grok"
    /// The user's own speech server, as the iPhone's Local Live call: the
    /// host relays the Watch's session to it and answers its turns in a
    /// Hermes chat (plugin 0.48).
    static let localLive = "local_live"
    /// The relay's bound on one message.
    static let maxMessageBytes = 64 * 1024
    /// What fits in one sealed message: the type, counter and tag go
    /// around it.
    static let maxPlainBytes = maxMessageBytes - 1 - 8 - 16
    static let salt = "conduit-watch-audio-v1"
    static let associatedDataTag = "conduit-watch-audio/1"

    enum Kind: UInt8 {
        case audio = 1
        case event = 2
        case control = 3
    }

    enum Direction: String {
        case watchToHost = "watch-to-host"
        case hostToWatch = "host-to-watch"
    }

    /// What the relay says about the other side, in clear.
    enum Notice: UInt8 {
        /// The Watch's socket came (sent to the host).
        case watchConnected = 1
        /// The Watch's socket went (sent to the host).
        case watchGone = 2
    }

    enum Failure: Error, Equatable {
        case malformed
        case didNotVerify
        case tooLarge
        case replayed
    }

    /// One stream's keys: one per direction, from the grant's root.
    struct Keys {
        let watchToHost: SymmetricKey
        let hostToWatch: SymmetricKey

        /// Nil unless `root` is 32 bytes and `streamID` 16.
        init?(root: Data, streamID: Data) {
            guard root.count == 32, streamID.count == 16 else { return nil }
            let material = SymmetricKey(data: root)
            let stream = WatchToolSeal.base64URL(streamID)
            func derive(_ direction: Direction) -> SymmetricKey {
                HKDF<SHA256>.deriveKey(
                    inputKeyMaterial: material,
                    salt: Data(WatchAudioBridgeWire.salt.utf8),
                    info: Data("conduit-watch-audio-v1 \(direction.rawValue) stream=\(stream)".utf8),
                    outputByteCount: 32
                )
            }
            watchToHost = derive(.watchToHost)
            hostToWatch = derive(.hostToWatch)
        }

        func key(_ direction: Direction) -> SymmetricKey {
            direction == .watchToHost ? watchToHost : hostToWatch
        }
    }

    static func associatedData(_ direction: Direction, grantID: String, streamID: Data, kind: Kind) -> Data {
        Data([
            associatedDataTag,
            direction.rawValue,
            "grant=\(grantID)",
            "sid=\(WatchToolSeal.base64URL(streamID))",
            "type=\(kind.rawValue)",
        ].joined(separator: "\n").utf8)
    }

    static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
        // 12 bytes: never throws.
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    static func seal(_ plain: Data, kind: Kind, counter: UInt64, keys: Keys, direction: Direction, grantID: String, streamID: Data) throws -> Data {
        guard plain.count <= maxPlainBytes else { throw Failure.tooLarge }
        let box = try ChaChaPoly.seal(
            plain,
            using: keys.key(direction),
            nonce: nonce(counter),
            authenticating: associatedData(direction, grantID: grantID, streamID: streamID, kind: kind)
        )
        var message = Data([kind.rawValue])
        withUnsafeBytes(of: counter.bigEndian) { message.append(contentsOf: $0) }
        message.append(box.ciphertext)
        message.append(box.tag)
        return message
    }

    static func open(_ message: Data, keys: Keys, direction: Direction, grantID: String, streamID: Data) throws -> (kind: Kind, counter: UInt64, plain: Data) {
        let bytes = [UInt8](message)
        guard bytes.count >= 1 + 8 + 16, bytes.count <= maxMessageBytes, let kind = Kind(rawValue: bytes[0]) else {
            throw Failure.malformed
        }
        let counter = bytes[1..<9].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let body = Data(bytes[9...])
        guard let box = try? ChaChaPoly.SealedBox(nonce: nonce(counter), ciphertext: body.dropLast(16), tag: body.suffix(16)) else {
            throw Failure.malformed
        }
        do {
            let plain = try ChaChaPoly.open(
                box,
                using: keys.key(direction),
                authenticating: associatedData(direction, grantID: grantID, streamID: streamID, kind: kind)
            )
            return (kind, counter, plain)
        } catch {
            throw Failure.didNotVerify
        }
    }

    /// The first message on each connection, in clear.
    static func hello(streamID: Data) -> Data {
        Data([helloType]) + streamID + Data([version])
    }

    /// The relay's notice, if `message` is one.
    static func notice(_ message: Data) -> Notice? {
        guard message.count == 2, message.first == 0 else { return nil }
        return Notice(rawValue: message[message.startIndex + 1])
    }

    /// A new stream id: 16 random bytes. Taken once per grant.
    static func newStreamID() -> Data {
        SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    }

    // MARK: Control

    /// Starts the engine. `briefing` is Conduit's rules, persona and
    /// memory (GPT-Live puts it in the instructions); `greeting` asks for
    /// a first line; `callOpening` makes the model open a call Hermes
    /// placed (#544), sent without a greeting (the host lets it win); `history` seeds a rejoined call's conversation.
    /// `resumeSessionID`: the Hermes chat a rejoining Local Live call
    /// carries on in (`Started.sessionID`). `approvals`: the Watch answers
    /// Hermes' approval requests on its own card (Local Live), so the host
    /// sends them (`ApprovalFrame`).
    static func start(engine: String, voice: String?, briefing: String?, greeting: String?, callOpening: Bool = false, history: [[String: Any]], resumeSessionID: String? = nil, approvals: Bool = false) -> Data {
        var message: [String: Any] = ["type": "start", "engine": engine]
        if let resumeSessionID, !resumeSessionID.isEmpty { message["resume_session_id"] = resumeSessionID }
        if approvals { message["approvals"] = true }
        if let voice, !voice.isEmpty { message["voice"] = voice }
        if let briefing, !briefing.isEmpty { message["briefing"] = briefing }
        if let greeting { message["greeting"] = greeting }
        if callOpening { message["call_opening"] = true }
        if !history.isEmpty { message["history"] = history }
        return (try? WatchToolSeal.json(message)) ?? Data()
    }

    static let end = Data(#"{"type":"end"}"#.utf8)

    /// Hermes' approval requests in a Local Live call, which the host sends
    /// as events on the call's stream when its start said `approvals`.
    enum ApprovalFrame: Equatable {
        /// The chat's oldest pending request: the one Hermes answers.
        /// `canApproveOnce` is false while more are pending or the command
        /// is shown only in part: the card then offers Deny only.
        case show(id: String, command: String, description: String, canApproveOnce: Bool)
        /// Hermes withdrew it, the turn ended, or it timed out.
        case gone(id: String)
        /// Hermes' answer to the Watch's answer.
        case done(id: String, resolved: Bool)
    }

    /// The host's approval frame in `plain`; nil for any other event.
    static func approvalFrame(_ plain: Data) -> ApprovalFrame? {
        guard plain.range(of: Data("\"conduit.approval".utf8)) != nil,
              let object = try? JSONSerialization.jsonObject(with: plain) as? [String: Any],
              let type = object["type"] as? String,
              let id = object["id"] as? String, !id.isEmpty else { return nil }
        switch type {
        case "conduit.approval":
            let choices = object["choices"] as? [String] ?? []
            // The host's own rule, kept here too: never once for a command
            // shown in part, or while the card might not be Hermes' oldest.
            let once = choices.contains(approveOnce) && object["cut"] as? Bool != true
                && (object["pending"] as? Int ?? 1) <= 1
            return .show(id: id, command: object["command"] as? String ?? "",
                         description: object["description"] as? String ?? "",
                         canApproveOnce: once)
        case "conduit.approval.gone":
            return .gone(id: id)
        case "conduit.approval.done":
            return .done(id: id, resolved: object["resolved"] as? Bool ?? false)
        default:
            return nil
        }
    }

    /// Hermes' approval choices, as the host takes them: a job's answer's.
    static let approveOnce = WatchJobAnswer.approve
    static let deny = WatchJobAnswer.deny

    /// The Watch's answer to the request `id`, sent as an event.
    static func approvalAnswer(id: String, approve: Bool) throws -> Data {
        try WatchToolSeal.json(["type": "conduit.approval.answer", "id": id, "choice": approve ? approveOnce : deny])
    }

    /// The rates the Watch's microphone and speaker run at: a call at any other can't be heard.
    static let watchInputRate = 16_000
    static let watchOutputRate = 24_000

    struct Started: Equatable {
        var engine: String
        var voice: String?
        var inputRate: Int
        var outputRate: Int
        var briefingApplied: Bool
        /// The host made the model speak first: a greeting or a call
        /// Hermes placed (`call_opening`).
        var greetingApplied: Bool
        /// Local Live: the Hermes chat the call's turns run in, which a
        /// rejoin names to carry on there.
        var sessionID: String? = nil
        /// GPT-Live: the host started the session on Codex's GA endpoint
        /// (`events: "ga"`), which speaks the GA Live events and drops the
        /// briefing the request carried (issue 2236).
        var gaEvents: Bool = false
        /// GPT-Live: the profile's own voice instructions, which the Watch
        /// sends with the briefing it appends (issue 4846).
        var voiceInstructions: String? = nil
        /// GPT-Live: what of a briefing too long for the session the host
        /// couldn't seed (with `briefingApplied`), which the Watch appends
        /// after the start as the iPhone does (issues 4342, 4846).
        var briefingRest: String? = nil
        /// GPT-Live: who the host says pays for the session, when it isn't
        /// the subscription (a `GPTLiveBilling`).
        var billing: String? = nil

        /// The Watch's microphone and speaker can run at this start's rates.
        var hasWatchRates: Bool {
            inputRate == WatchAudioBridgeWire.watchInputRate && outputRate == WatchAudioBridgeWire.watchOutputRate
        }

        /// The event set a GPT-Live session on this start speaks.
        var gptLiveDialect: GPTLiveProtocol.Dialect {
            GPTLiveProtocol.Dialect(billing.flatMap(GPTLiveBilling.init(rawValue:)) ?? .subscription, gaEvents: gaEvents)
        }

        /// Whether the Watch gives the briefing itself: always on Codex's GA
        /// endpoint, which drops the request's whatever the host says, and
        /// not on Nous credits, whose session took it as instructions.
        var sendsBriefing: Bool {
            gaEvents && !(billing == GPTLiveBilling.nous.rawValue && briefingApplied)
        }

        /// The billing the call may go on with: `granted`, as the iPhone
        /// told the host, or nil when the host started on another.
        func confirmedBilling(granted: String?) -> GPTLiveBilling? {
            let subscription = GPTLiveBilling.subscription.rawValue
            guard (billing ?? subscription) == (granted ?? subscription) else { return nil }
            return GPTLiveBilling(rawValue: billing ?? subscription)
        }
    }

    /// Whether the Watch sends its own opening turn (a call Hermes placed
    /// says why it rang, any other call the user's greeting): once, never
    /// on a rejoin, and only when the host didn't already have the model
    /// speak first, as an older plugin did (#544, notifier #541).
    static func sendsOpeningTurn(rejoining: Bool, started: Started) -> Bool {
        !rejoining && !started.greetingApplied
    }

    enum Control: Equatable {
        case started(Started)
        /// The engine's session ended: "ended" when asked, "error" after
        /// an error message, otherwise the engine's or the host's reason.
        case ended(reason: String?)
        /// A start the host refused or a session that failed: bad_request,
        /// busy, unavailable, rate_limited, refused, unreachable, failed,
        /// version or streams_spent, with a message for the user.
        case error(code: String?, message: String)
    }

    /// The host's refusal of a hello past the grant's streams: the call
    /// can't reconnect on this grant, so it ends rather than retrying.
    static let streamsSpent = "streams_spent"
    /// The call on Nous credits reached the user's time limit: over, however
    /// many streams are left.
    static let timeLimit = "time_limit"

    static func control(_ plain: Data) -> Control? {
        guard let object = try? JSONSerialization.jsonObject(with: plain) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        switch type {
        case "started":
            return .started(Started(
                engine: object["engine"] as? String ?? "",
                voice: object["voice"] as? String,
                inputRate: object["input_rate"] as? Int ?? watchInputRate,
                outputRate: object["output_rate"] as? Int ?? watchOutputRate,
                briefingApplied: object["briefing_applied"] as? Bool ?? false,
                greetingApplied: object["greeting_applied"] as? Bool ?? false,
                sessionID: (object["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                gaEvents: object["events"] as? String == "ga",
                voiceInstructions: (object["voice_instructions"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 },
                briefingRest: object["briefing_applied"] as? Bool == true
                    ? (object["briefing_rest"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    : nil,
                billing: object["billing"] as? String
            ))
        case "ended":
            return .ended(reason: object["reason"] as? String)
        case "error":
            return .error(code: object["code"] as? String, message: object["message"] as? String ?? "")
        default:
            return nil
        }
    }

    /// PCM16LE mono, as the bridge carries audio.
    static func pcm(_ samples: [Int16]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func samples(_ pcm: Data) -> [Int16] {
        let bytes = [UInt8](pcm)
        return stride(from: 0, to: bytes.count - 1, by: 2).map { Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8) }
    }
}

/// One connection's sealing state: its stream id and keys, the counter it
/// sends with and the newest it accepted.
struct WatchAudioBridgeStream {
    let grantID: String
    let streamID: Data
    let keys: WatchAudioBridgeWire.Keys
    private(set) var sent: UInt64 = 0
    private(set) var received: UInt64?

    init?(grantID: String, root: Data, streamID: Data = WatchAudioBridgeWire.newStreamID()) {
        guard let keys = WatchAudioBridgeWire.Keys(root: root, streamID: streamID) else { return nil }
        self.grantID = grantID
        self.streamID = streamID
        self.keys = keys
    }

    mutating func seal(_ plain: Data, kind: WatchAudioBridgeWire.Kind) throws -> Data {
        let message = try WatchAudioBridgeWire.seal(plain, kind: kind, counter: sent, keys: keys, direction: .watchToHost, grantID: grantID, streamID: streamID)
        sent += 1
        return message
    }

    /// Checked once it verifies, so a forged counter can't move the window.
    mutating func open(_ message: Data) throws -> (kind: WatchAudioBridgeWire.Kind, plain: Data) {
        let opened = try WatchAudioBridgeWire.open(message, keys: keys, direction: .hostToWatch, grantID: grantID, streamID: streamID)
        if let received, opened.counter <= received { throw WatchAudioBridgeWire.Failure.replayed }
        received = opened.counter
        return (opened.kind, opened.plain)
    }
}

/// A Local Live call's own approval requests on the Watch's card, beside a
/// background job's: what the host's frames, a tap and an answer that
/// couldn't be sent do to the list the card shows (the call's request
/// first, since the call waits on it).
struct WatchCallApprovals {
    /// Requests the host said are over (answered, withdrawn, timed out):
    /// an answer that couldn't be sent never brings one of them back.
    private(set) var settled: Set<String> = []
    /// The call's current stream: frames a replaced stream still delivers
    /// (it closes a moment after the next opens) are none of the card's.
    private(set) var stream = 0

    /// A new stream (the host shows it whatever is still pending): the
    /// card starts over, and only this stream's frames count from now.
    mutating func begin(_ approvals: inout [WatchJobAnswer.Approval]) -> Int {
        reset(&approvals)
        stream &+= 1
        return stream
    }

    /// Applies the host's frame from `stream` to `approvals`; true when it
    /// put up a request that wasn't on screen (worth a tap on the wrist).
    /// A replaced stream's frame changes nothing.
    @discardableResult
    mutating func apply(_ frame: WatchAudioBridgeWire.ApprovalFrame, from stream: Int, to approvals: inout [WatchJobAnswer.Approval]) -> Bool {
        guard stream == self.stream else { return false }
        switch frame {
        case .show(let id, let command, let description, let canApproveOnce):
            settled.remove(id)
            let isNew = !approvals.contains { $0.isCallRequest && $0.requestID == id }
            approvals.removeAll { $0.isCallRequest }
            approvals.insert(WatchJobAnswer.Approval(grantID: "", jobID: "", title: description, requestID: id,
                                                     command: command, description: "", canApproveOnce: canApproveOnce),
                             at: 0)
            return isNew
        case .gone(let id), .done(let id, true):
            settled.insert(id)
            approvals.removeAll { $0.isCallRequest && $0.requestID == id }
        case .done(_, false):
            // Not taken: the host shows the card again (or the next).
            break
        }
        return false
    }

    /// The card the user answered, back after its answer couldn't be sent;
    /// false when it stays away: the host settled it meanwhile, or another
    /// request took its place.
    func restore(_ approval: WatchJobAnswer.Approval, from stream: Int, to approvals: inout [WatchJobAnswer.Approval]) -> Bool {
        guard stream == self.stream, approval.isCallRequest, !settled.contains(approval.requestID),
              !approvals.contains(where: \.isCallRequest) else { return false }
        approvals.insert(approval, at: 0)
        return true
    }

    /// The call's end (and the start of each stream).
    mutating func reset(_ approvals: inout [WatchJobAnswer.Approval]) {
        settled = []
        approvals.removeAll { $0.isCallRequest }
    }
}

extension WatchVoiceWire.AudioBridge {
    /// Whether the host's grant is for `billing`: one that names none (an
    /// older plugin's) is for the subscription.
    func pays(with billing: GPTLiveBilling) -> Bool {
        (self.billing ?? GPTLiveBilling.subscription.rawValue) == billing.rawValue
    }
}
