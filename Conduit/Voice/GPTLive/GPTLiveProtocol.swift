//
//  GPTLiveProtocol.swift
//  Conduit
//
//  Wire format for GPT-Live, carried over the WebRTC `oai-events` data
//  channel. Audio travels as WebRTC media tracks, not as events. Pure
//  encode/decode, so every message shape is unit-testable.
//
//  A call speaks one of two event sets (`Dialect`):
//
//  - `.ga`: the GA Live events. The public GPT-Live API (an API-key call,
//    the same events Hermes desktop's voice mode uses) speaks them, and so
//    does a ChatGPT-plan call on Codex's `/backend-api/codex/live/sessions`,
//    which the host reports with `events: "ga"` (issue 2236).
//    `session.input_transcript.delta` / `session.output_transcript.delta`,
//    `session.delegation.created` (which carries no text), and appends as
//    `session.commentary.append` (said aloud), `session.thinking.append`
//    (quiet) or `session.instructions.append` (the briefing, which a Codex
//    session otherwise never gets: its `session.started` brings
//    instructions of its own). It has no `turn.done`: `TurnAssembler` makes
//    one on a delegation or a quiet stretch. On the phone, assistant speech
//    leaves the user's transcript open so an interrupted question stays whole.
//  - `.frameless`: Codex's earlier "frameless" events, which a ChatGPT plan
//    still speaks on accounts the GA endpoint hasn't reached. The model
//    hands work to the client with a delegation; the client answers on it
//    with `delegation.context.append` ("speakable" to be said aloud,
//    "commentary" for quiet progress) and adds context of its own with
//    `session.context.append`. It sends its own `turn.done`.
//
//  Each appended text is at most 500 UTF-8 bytes.
//

import Foundation

/// Local transcript evidence for phone and Watch. Only the result data can
/// match, never the instructions, job title or user's question. No wire change.
struct GPTLiveAnswerEvidence {
    private let anchors: Set<String>
    private let numbers: Set<String>
    private let quantities: Set<String>

    init(prompt: String) {
        var data = prompt
        if let start = prompt.range(of: "<latest_reply>\n") {
            data = String(prompt[start.upperBound...]).replacingOccurrences(of: "</latest_reply>", with: "")
        } else if let start = prompt.range(of: "]\n\n") {
            data = String(prompt[start.upperBound...])
        } else if let start = prompt.range(of: "then stop: ") {
            data = String(prompt[start.upperBound...])
        }
        quantities = Self.quantities(in: data)
        let words = Self.tokens(data)
        let ignored: Set<String> = ["a", "i", "it", "an", "the", "is", "are", "of", "in", "at", "to", "and", "for", "on", "you", "your", "this", "that", "with", "from", "as", "was", "will", "be", "have", "has", "all"]
        let meaningful = words.subtracting(ignored)
        anchors = meaningful.isEmpty ? words : meaningful
        numbers = words.filter { $0.allSatisfy(\.isNumber) }
    }

    private static func tokens(_ text: String) -> Set<String> {
        let normalized = text.lowercased().replacingOccurrences(of: #"\b[a-z]+n['’]t\b"#, with: "not", options: .regularExpression)
        return Set(normalized.split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    private static func quantities(in text: String) -> Set<String> {
        let pattern = #"\p{N}+(?:[.,]\p{N}+)?\s*(?:minutes?|hours?|seconds?|heures?|secondes?|min|km|miles?)\b"#
        var rest = text.lowercased()[...]
        var found: Set<String> = []
        while let range = rest.range(of: pattern, options: .regularExpression) {
            found.insert(String(rest[range].filter { !$0.isWhitespace }))
            rest = rest[range.upperBound...]
        }
        return found
    }

    /// Two results can be spoken in one turn. Require a distinct, spoken
    /// anchor for each before settling both; shared words cannot identify one.
    static func confirmed<ID>(_ candidates: [(ID, Self)], in text: String) -> [ID] {
        let spoken = tokens(text)
        let hits = candidates.filter { $0.1.matches(text) }
        // A short answer wholly contained in a longer pending one is
        // ambiguous if the model also named the longer answer's details.
        if let hit = hits.first, hits.count == 1, candidates.contains(where: { other in
            hit.1.anchors.isStrictSubset(of: other.1.anchors) &&
                !other.1.anchors.subtracting(hit.1.anchors).isDisjoint(with: spoken)
        }) { return [] }
        guard hits.count > 1 else { return hits.map { $0.0 } }
        var counts: [String: Int] = [:]
        for (_, evidence) in hits {
            for word in evidence.anchors { counts[word, default: 0] += 1 }
        }
        guard hits.allSatisfy({ hit in
            hit.1.anchors.contains { counts[$0] == 1 && spoken.contains($0) }
        }) else { return [] }
        return hits.map { $0.0 }
    }

    func matches(_ transcript: String) -> Bool {
        guard !anchors.isEmpty else { return false }
        let words = Self.tokens(transcript)
        let negation: Set<String> = ["not", "never", "no", "cannot", "pas", "nicht"]
        guard anchors.isDisjoint(with: negation) == words.isDisjoint(with: negation) else { return false }
        guard numbers.isSubset(of: words) else { return false }
        if !quantities.isEmpty {
            guard quantities.isSubset(of: Self.quantities(in: transcript)) else { return false }
            let generic: Set<String> = ["a", "an", "i", "it", "its", "the", "this", "that", "is", "are", "of", "in", "at", "to", "and", "for", "on", "you", "your", "with", "from", "as", "was", "will", "be", "take", "takes", "about", "around", "minute", "minutes", "hour", "hours", "second", "seconds", "heure", "heures", "seconde", "secondes", "min", "km", "mile", "miles"]
            let topic = anchors.subtracting(generic).subtracting(numbers)
            if topic.isEmpty || words.subtracting(generic).subtracting(numbers).isEmpty { return true }
            // A pending update cannot borrow the previous subject's duration.
            let clauses = transcript.lowercased().replacingOccurrences(
                of: #"[!?;。！？\n]|\.(?!\d)|\b(?:and|but|et|mais)\b"#, with: "\n", options: .regularExpression
            )
            return clauses.split(separator: "\n").contains { clause in
                !topic.isDisjoint(with: Self.tokens(String(clause))) &&
                    !quantities.isDisjoint(with: Self.quantities(in: String(clause)))
            }
        }
        return anchors.intersection(words).count >= min(3, anchors.count)
    }
}

/// Who pays for a GPT-Live call. The raw values are the host's `billing`
/// request field and its answer's `auth`. Here, not with the client, because
/// the Watch target shares this file.
enum GPTLiveBilling: String, Codable, Equatable, CaseIterable {
    /// The ChatGPT subscription the Hermes host is signed in to.
    case subscription
    /// The Hermes host's OpenAI API key, billed per minute.
    case api
    /// The Nous credits of the account the Hermes host is signed in to,
    /// billed per second.
    case nous

    /// Billed by call time, unlike the ChatGPT plan: chosen only after a
    /// confirmation, with a time limit, on the GA events.
    var isMetered: Bool { self != .subscription }
}

enum GPTLiveProtocol {
    /// The data channel the events travel on (negotiated with the offer).
    static let dataChannelLabel = "oai-events"
    /// The most UTF-8 bytes one context append may carry.
    static let contextAppendMaxBytes = 500
    /// Prepended to each chunk when a briefing must fall back to frameless
    /// commentary appends, where the model can otherwise answer each piece out
    /// loud (#4091). Kept short so every chunk stays within `contextAppendMaxBytes`.
    static let framelessBriefingChunkPrefix = "[Background instructions only. Don't respond.] "

    /// Which event set a call speaks, from the path the host billed and the
    /// events it reported.
    enum Dialect: Equatable {
        /// Codex's earlier "frameless" events (a ChatGPT plan the GA
        /// endpoint hasn't reached).
        case frameless
        /// The GA Live events: an API-key or Nous-credits call, or a ChatGPT-plan call the
        /// host started on Codex's GA endpoint.
        case ga

        init(_ billing: GPTLiveBilling, gaEvents: Bool = false) {
            self = billing.isMetered || gaEvents ? .ga : .frameless
        }
    }

    // MARK: Server → client

    enum ServerEvent: Equatable {
        /// `session.started` / `session.updated`.
        case sessionStarted(id: String?)
        /// A fragment of what the user said (no timestamps).
        case inputTranscript(String)
        case speechStarted
        /// A fragment of what the model is saying.
        case outputTranscript(String)
        /// A finished turn with its whole transcript.
        case turnDone(role: String, transcript: String)
        /// The model handed work to the client. `text` is what the item
        /// carried, often empty: the request is then in the transcript.
        case delegation(id: String, text: String)
        case error(code: String?, message: String)
        case sessionClosed(reason: String?)
    }

    /// Decodes one data-channel message. Nil for anything Conduit doesn't
    /// use (or can't parse).
    static func decode(_ text: String) -> ServerEvent? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
        return decode(object)
    }

    static func decode(_ object: [String: Any]) -> ServerEvent? {
        guard let type = object["type"] as? String else { return nil }
        switch type {
        case "session.started", "session.updated":
            return .sessionStarted(id: (object["session"] as? [String: Any])?["id"] as? String)
        case "input_audio_buffer.speech_started":
            return .speechStarted
        case "input_transcript.added":
            return transcriptText(object).map(ServerEvent.inputTranscript)
        case "output_transcript.added":
            return transcriptText(object).map(ServerEvent.outputTranscript)
        // The GA names: no event shares a name with the frameless set, so
        // one decoder reads both.
        case "session.input_transcript.delta":
            return (object["delta"] as? String).map(ServerEvent.inputTranscript)
        case "session.output_transcript.delta":
            return (object["delta"] as? String).map(ServerEvent.outputTranscript)
        case "session.delegation.created":
            // The request itself is in the transcript, never in the event.
            guard let delegation = object["delegation"] as? [String: Any],
                  (delegation["target"] as? String ?? "client") == "client",
                  let id = delegation["id"] as? String, !id.isEmpty else { return nil }
            return .delegation(id: id, text: "")
        case "turn.done":
            guard let turn = object["turn"] as? [String: Any],
                  let role = turn["role"] as? String,
                  let transcript = turn["transcript"] as? String else { return nil }
            return .turnDone(role: role, transcript: transcript)
        case "delegation.created":
            guard let item = object["item"] as? [String: Any],
                  item["type"] as? String == "delegation",
                  item["target"] as? String == "client",
                  let id = item["id"] as? String, !id.isEmpty else { return nil }
            let text = (item["content"] as? [[String: Any]] ?? [])
                .filter { $0["type"] as? String == "input_text" }
                .compactMap { $0["text"] as? String }
                .joined()
            return .delegation(id: id, text: text)
        case "error":
            let error = object["error"] as? [String: Any]
            let message = error?["message"] as? String ?? object["message"] as? String ?? ""
            return .error(code: error?["code"] as? String, message: message)
        case "session.closed":
            return .sessionClosed(reason: object["reason"] as? String)
        default:
            return nil
        }
    }

    private static func transcriptText(_ object: [String: Any]) -> String? {
        (object["item"] as? [String: Any])?["text"] as? String
    }

    // MARK: Client → server

    enum Channel: String {
        /// Said aloud (paraphrased) by the model.
        case speakable
        /// Quiet context: progress, state the model may use.
        case commentary
        /// Added to the model's instructions: the briefing. The frameless
        /// events have no such append, so there it goes as commentary.
        case instructions
    }

    /// A briefing sent after the start, with the profile's own voice
    /// instructions the host handed back (`voice_instructions`: the session
    /// didn't take the briefing they were seeded in, as on Codex's GA
    /// endpoint): before the language rule, which ends every briefing, or
    /// at the end of one without it (issue 4846).
    static func briefing(_ briefing: String, withVoiceInstructions block: String?) -> String {
        guard let block = block?.trimmingCharacters(in: .whitespacesAndNewlines), !block.isEmpty else { return briefing }
        guard let rule = briefing.range(of: "\nLanguage: ", options: .backwards) else {
            return briefing + "\n" + block
        }
        let head = String(briefing[..<rule.lowerBound])
        return head + (head.isEmpty ? "" : "\n") + block + String(briefing[rule.lowerBound...])
    }

    /// Appends for `text`, one message per 500-byte chunk. With a
    /// delegation id they answer that delegation; without, they add to the
    /// session. Instructions always add to the session.
    static func contextAppendMessages(_ text: String, channel: Channel, delegationID: String? = nil, dialect: Dialect) -> [[String: Any]] {
        switch dialect {
        case .ga:
            return chunks(text).map { chunk -> [String: Any] in
                switch channel {
                case .instructions:
                    return ["type": "session.instructions.append", "content": chunk]
                case .speakable, .commentary:
                    return [
                        "type": channel == .speakable ? "session.commentary.append" : "session.thinking.append",
                        "content": chunk,
                        // Null adds to the session rather than a delegation.
                        "delegation_id": delegationID.map { $0 as Any } ?? NSNull(),
                    ]
                }
            }
        case .frameless:
            let delegationID = channel == .instructions ? nil : delegationID
            let wireChannel: Channel = channel == .instructions ? .commentary : channel
            let prefix = channel == .instructions ? framelessBriefingChunkPrefix : ""
            let chunkLimit = contextAppendMaxBytes - prefix.utf8.count
            return chunks(text, limit: chunkLimit).map { chunk in
                var message: [String: Any] = [
                    "type": delegationID == nil ? "session.context.append" : "delegation.context.append",
                    "channel": wireChannel.rawValue,
                    "content": [["type": "input_text", "text": prefix + chunk]],
                ]
                if let delegationID { message["delegation_item_id"] = delegationID }
                return message
            }
        }
    }

    static func sessionCloseMessage() -> [String: Any] { ["type": "session.close"] }

    /// Splits `text` (trimmed) into pieces of at most `limit` UTF-8 bytes,
    /// never inside a character. A single character over the limit (an
    /// extreme emoji sequence) is split between its scalars instead.
    static func chunks(_ text: String, limit: Int = contextAppendMaxBytes) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var result: [String] = []
        var current = ""
        var bytes = 0
        func append(_ piece: String, size: Int) {
            if bytes + size > limit, !current.isEmpty {
                result.append(current)
                current = ""
                bytes = 0
            }
            current += piece
            bytes += size
        }
        for character in trimmed {
            let size = String(character).utf8.count
            if size <= limit {
                append(String(character), size: size)
            } else {
                for scalar in character.unicodeScalars {
                    append(String(scalar), size: String(scalar).utf8.count)
                }
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    static func encode(_ message: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Turns (GA events)

    /// Makes the `turn.done` the GA events don't send. On the phone, a
    /// user's words stay together when the assistant talks over them. A
    /// delegation, an explicit completion or user quiet still ends the turn.
    struct TurnAssembler {
        /// The model's turn ends after this long without new words.
        static let quietInterval: Duration = .milliseconds(1500)
        /// The user's lasts longer: people pause mid-sentence.
        static let userQuietInterval: Duration = .seconds(3)

        private let keepsUserTurnAcrossAssistantSpeech: Bool
        private var userText: String?
        private var assistantText: String?
        private var tailUntil: TimeInterval?
        private var isDelegatedTail = false
        private var delegationIDs: Set<String> = []
        /// The call's end phrases: a handoff made on words that may still
        /// go on ("Hang up… the laundry") follows the turn once it closes.
        private let endPhrases: [String]
        private var held: [ServerEvent] = []

        init(keepsUserTurnAcrossAssistantSpeech: Bool = false, endPhrases: [String] = []) {
            self.keepsUserTurnAcrossAssistantSpeech = keepsUserTurnAcrossAssistantSpeech
            self.endPhrases = endPhrases
        }

        /// Whether a handoff waits for the rest of the user's words: only
        /// they put the quiet moment off.
        var holdsHandoff: Bool { !held.isEmpty }

        var hasOpenUserTurn: Bool { userText != nil }
        var hasOpenAssistantTurn: Bool { assistantText != nil }

        /// Whether a turn is open (and a quiet timer should run).
        var hasOpenTurn: Bool { hasOpenUserTurn || hasOpenAssistantTurn }

        /// The single quiet timer's interval when turns alternate, on Watch.
        var openTurnQuietInterval: Duration { hasOpenUserTurn ? Self.userQuietInterval : Self.quietInterval }

        /// The events to hand on for `event`: a `turnDone` first when it
        /// closes the open turn, then the event itself.
        mutating func receive(_ event: ServerEvent, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [ServerEvent] {
            switch event {
            case .speechStarted:
                tailUntil = nil
                return (isDelegatedTail ? closeUserTurn() : []) + [event]
            case .inputTranscript(let fragment):
                let done = flushAssistantTurn()
                if userText == nil {
                    isDelegatedTail = tailUntil.map { now <= $0 } == true
                    tailUntil = nil
                    userText = ""
                }
                userText?.append(fragment)
                return done.map { [$0, event] } ?? [event]
            case .outputTranscript(let fragment):
                // A spent tail must not be folded into a fresh follow-up when the
                // phone's longer user-quiet timer fires. Keep unspent questions open.
                if !fragment.isEmpty { tailUntil = nil }
                // Transcription runs behind the audio: "Hang" stays open for
                // its "up" while the model talks, on the Watch too.
                let goesOn = holdsHandoff && userText.map { VoiceSpokenCommands.mayGoOnToHangUp($0, endPhrases: endPhrases) } == true
                let keeps = goesOn || keepsUserTurnAcrossAssistantSpeech && !(isDelegatedTail && !fragment.isEmpty)
                let done = keeps ? [] : closeUserTurn()
                if assistantText == nil { assistantText = "" }
                assistantText?.append(fragment)
                return done + [event]
            case .delegation(let id, _):
                guard delegationIDs.insert(id).inserted else { return [] }
                if let userText, !held.isEmpty || VoiceSpokenCommands.mayGoOnToHangUp(userText, endPhrases: endPhrases) {
                    held.append(event)
                    return []
                }
                guard let done = flushUserTurn() else { return [event] }
                tailUntil = now + LiveDelegationAdmission.tailWindow
                return [done, event]
            case .sessionClosed:
                return closeUserTurn() + [flushAssistantTurn()].compactMap { $0 } + [event]
            case .turnDone(let role, _):
                // An explicit completion owns its speaker's text. On Watch
                // this also preserves the existing single open turn rule.
                if !keepsUserTurnAcrossAssistantSpeech || role == "user" { userText = nil }
                if !keepsUserTurnAcrossAssistantSpeech || role == "assistant" { assistantText = nil }
                return [event] + (userText == nil ? takeHeld() : [])
            default:
                return [event]
            }
        }

        /// Closes the single open turn used by the Watch's timer.
        mutating func flush() -> ServerEvent? {
            flushUserTurn() ?? flushAssistantTurn()
        }

        /// The handoffs that waited for the user's turn, to pass on right
        /// after the `turnDone` a flush returned.
        mutating func takeHeld() -> [ServerEvent] {
            defer { held = [] }
            return held
        }

        private mutating func closeUserTurn() -> [ServerEvent] {
            guard let done = flushUserTurn() else { return [] }
            return [done] + takeHeld()
        }

        mutating func flushUserTurn() -> ServerEvent? {
            guard let userText else { return nil }
            self.userText = nil
            isDelegatedTail = false
            return .turnDone(role: "user", transcript: userText)
        }

        mutating func flushAssistantTurn() -> ServerEvent? {
            guard let assistantText else { return nil }
            self.assistantText = nil
            return .turnDone(role: "assistant", transcript: assistantText)
        }
    }

    // MARK: Seeded history

    /// A conversation item for the session's `history` (the host passes it
    /// on as `initial_items`).
    static func historyItem(role: String, text: String) -> [String: Any] {
        [
            "type": "message",
            "role": role,
            "content": [["type": role == "assistant" ? "output_text" : "input_text", "text": text]],
        ]
    }
}
