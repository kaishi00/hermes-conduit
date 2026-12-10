//
//  WatchVoiceWire.swift
//  Conduit and the Conduit Watch app
//
//  What the Apple Watch and the iPhone send each other over
//  WatchConnectivity for a Watch voice call
//  (designs/apple-watch-voice-direct.md, apple-watch-gpt-live.md): small
//  Codable values in a message dictionary.
//

import Foundation

enum WatchVoiceWire {
    /// Bumped when either side changes what a message means; a mismatch
    /// refuses the call instead of misreading it.
    // Version 4 separates provider selection and Qwen token semantics.
    // Older Watches must update before receiving Qwen credentials.
    static let version = 4
    /// The message dictionary's only key.
    static let messageKey = "wv"

    /// A short-lived Gemini or Qwen credential obtained through Hermes.
    /// The permanent provider key is never sent to the Watch. Qwen uses
    /// this credential in an Authorization header, not Google's URL auth.
    struct DirectToken: Codable, Equatable {
        var token: String
        var expiresAt: Date?
        var newSessionExpiresAt: Date?
        var model: String
        var webSocketURL: String
        var voice: String? = nil
        var provider: DirectLiveProvider? = nil
    }

    /// Everything a Watch call needs to run Gemini Live the way a call on
    /// the iPhone does, built there: the same instructions, functions and
    /// voice, and a token for the first connection.
    struct DirectSession: Codable, Equatable {
        var token: DirectToken
        /// `DirectSetup` as zlib-compressed JSON: the instructions carry
        /// the persona and memory, which can be long.
        var setup: Data
        /// The setup's uncompressed size, for the log.
        var setupBytes: Int
        var googleSearch: Bool
        var voice: String?
        /// The call's greeting turn, when the user asked for one.
        var openingPrompt: String?
        /// Lets the call's lookups reach Hermes through the push relay
        /// while the iPhone can't be reached. Nil when the host can't
        /// grant one: lookups then go through the iPhone only.
        var toolGrant: DirectToolGrant?
        /// The profile's spoken end phrases: the user saying one ends the
        /// call, as on the iPhone. Nil from an older iPhone.
        var endPhrases: [String]? = nil
        /// Gemini 4 Live's thinking level, as the phone's calls use it.
        /// Nil is its fast mode (and an older iPhone's).
        var thinking: GeminiLiveProtocol.ThinkingLevel? = nil
    }

    /// One call's grant to run web_search and recall_memory, and with the
    /// user's job setting Hermes jobs, through the push relay, without the
    /// iPhone (designs/apple-watch-voice-direct.md, "Wrist-down tools
    /// through the relay"). It works for this call's Hermes profile, those
    /// tools, half an hour and a call budget. The
    /// key seals what the Watch asks and what Hermes answers; the relay
    /// never gets it, and keeps only a hash of `watchKey`.
    struct DirectToolGrant: Codable, Equatable {
        var grantID: String
        /// The relay's https base URL.
        var relayURL: String
        /// The 32-byte root of the grant's two sealing keys, base64url.
        var key: String
        /// The Watch's key to the grant on the relay, base64url.
        var watchKey: String
        var expiresAt: Date?
        var tools: [String]
        var maxCalls: Int
        /// The jobs one call may start through the relay, when the grant
        /// carries jobs ("Wrist-down jobs through the relay").
        var maxJobs: Int?
        /// The user lets the model answer job approvals by voice; set by
        /// the iPhone from its setting, not by the host.
        var voiceApprovals: Bool?
        /// A renewal: the previous grant whose jobs Hermes moved to this
        /// one, so the Watch follows them here.
        var jobsCarriedFrom: String?
        /// The call's audio bridge for GPT-Live (and Grok) through the
        /// Hermes host, when asked for (designs/apple-watch-gpt-live.md).
        var audio: AudioBridge?
        /// The names a job may give the user's profiles ("for Fam, …"),
        /// where the host runs jobs on others (plugin 0.11); set by the
        /// iPhone. Nil: a job for another profile goes through the iPhone.
        var jobProfiles: [JobProfileName]? = nil
        /// The other profiles the host runs this call's jobs on; a job for
        /// any other goes through the iPhone.
        var hostJobProfiles: [String]? = nil
        /// The front model's setup, carried from the iPhone so the Watch's
        /// call answers turns in agent mode the way the iPhone's does. Nil:
        /// Hermes answers its own turns.
        var agent: DirectAgent? = nil

        init(grantID: String, relayURL: String, key: String, watchKey: String,
             expiresAt: Date?, tools: [String], maxCalls: Int, maxJobs: Int? = nil,
             voiceApprovals: Bool? = nil, jobsCarriedFrom: String? = nil,
             audio: AudioBridge? = nil, jobProfiles: [JobProfileName]? = nil,
             hostJobProfiles: [String]? = nil, agent: DirectAgent? = nil) {
            self.grantID = grantID
            self.relayURL = relayURL
            self.key = key
            self.watchKey = watchKey
            self.expiresAt = expiresAt
            self.tools = tools
            self.maxCalls = maxCalls
            self.maxJobs = maxJobs
            self.voiceApprovals = voiceApprovals
            self.jobsCarriedFrom = jobsCarriedFrom
            self.audio = audio
            self.jobProfiles = jobProfiles
            self.hostJobProfiles = hostJobProfiles
            self.agent = agent
        }

        // The gateway writes snake_case; without this the Watch can only
        // read grants Swift encoded for it, never one the plugin minted.
        private enum CodingKeys: String, CodingKey {
            case grantID = "grant_id"
            case relayURL = "relay_url"
            case key, watchKey = "watch_key", expiresAt = "expires_at"
            case tools, maxCalls = "max_calls", maxJobs = "max_jobs"
            case voiceApprovals = "voice_approvals"
            case jobsCarriedFrom = "jobs_carried_from"
            case audio, jobProfiles = "job_profiles", hostJobProfiles = "host_job_profiles"
            case agent
            // The camelCase the iPhone speaks, so a shipped Watch still
            // reads a grant this app encodes.
            case grantIDCamel = "grantID", relayURLCamel = "relayURL"
            case watchKeyCamel = "watchKey", expiresAtCamel = "expiresAt"
            case maxCallsCamel = "maxCalls", maxJobsCamel = "maxJobs"
            case voiceApprovalsCamel = "voiceApprovals"
            case jobsCarriedFromCamel = "jobsCarriedFrom"
            case jobProfilesCamel = "jobProfiles", hostJobProfilesCamel = "hostJobProfiles"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func either<T: Decodable>(_ snake: CodingKeys, _ camel: CodingKeys,
                                      _ fallback: T) throws -> T {
                (try? c.decode(T.self, forKey: snake))
                    ?? (try? c.decode(T.self, forKey: camel)) ?? fallback
            }
            func optional<T: Decodable>(_ snake: CodingKeys, _ camel: CodingKeys) throws -> T? {
                (try? c.decodeIfPresent(T.self, forKey: snake))
                    ?? (try? c.decodeIfPresent(T.self, forKey: camel)) ?? nil
            }
            grantID = try either(.grantID, .grantIDCamel, "")
            relayURL = try either(.relayURL, .relayURLCamel, "")
            key = try c.decode(String.self, forKey: .key)
            watchKey = try either(.watchKey, .watchKeyCamel, "")
            // Epoch or ISO: a numeric expiry would throw under .iso8601, and
            // the either() fallback silently marked the grant expired.
            let seconds: Double? = try? optional(.expiresAt, .expiresAtCamel)
            if let seconds {
                expiresAt = Date(timeIntervalSince1970: seconds)
            } else {
                expiresAt = flexibleDate((try? optional(.expiresAt, .expiresAtCamel)) as String?)
            }
            tools = try c.decode([String].self, forKey: .tools)
            maxCalls = try either(.maxCalls, .maxCallsCamel, 0)
            maxJobs = try optional(.maxJobs, .maxJobsCamel)
            voiceApprovals = try optional(.voiceApprovals, .voiceApprovalsCamel)
            jobsCarriedFrom = try optional(.jobsCarriedFrom, .jobsCarriedFromCamel)
            audio = try c.decodeIfPresent(AudioBridge.self, forKey: .audio)
            jobProfiles = try optional(.jobProfiles, .jobProfilesCamel)
            hostJobProfiles = try optional(.hostJobProfiles, .hostJobProfilesCamel)
            // Same key both ways, so no either/optional dance.
            agent = try c.decodeIfPresent(DirectAgent.self, forKey: .agent)
        }

        /// Out goes camelCase: the Watch apps already installed read only
        /// these keys, and a snake_case grant would be dropped silently.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(grantID, forKey: .grantIDCamel)
            try c.encode(relayURL, forKey: .relayURLCamel)
            try c.encode(key, forKey: .key)
            try c.encode(watchKey, forKey: .watchKeyCamel)
            // Seconds since 1970, to match the decoder: a synthesized Date
            // would go out as seconds since 2001 and arrive 31 years expired.
            if let expiresAt {
                try c.encode(expiresAt.timeIntervalSince1970, forKey: .expiresAtCamel)
            }
            try c.encode(tools, forKey: .tools)
            try c.encode(maxCalls, forKey: .maxCallsCamel)
            try c.encodeIfPresent(maxJobs, forKey: .maxJobsCamel)
            try c.encodeIfPresent(voiceApprovals, forKey: .voiceApprovalsCamel)
            try c.encodeIfPresent(jobsCarriedFrom, forKey: .jobsCarriedFromCamel)
            try c.encodeIfPresent(audio, forKey: .audio)
            try c.encodeIfPresent(jobProfiles, forKey: .jobProfilesCamel)
            try c.encodeIfPresent(hostJobProfiles, forKey: .hostJobProfilesCamel)
            try c.encodeIfPresent(agent, forKey: .agent)
        }
    }

    /// One of the user's profiles as a job may name it: the profile
    /// (nil: the call's own) and every name it goes by, a bot's included.
    struct JobProfileName: Codable, Equatable {
        var profile: String?
        var names: [String]
    }

    /// Where the Watch dials the host's audio bridge: the relay's
    /// wss://…/v1/watch-audio/{grant}/watch, with the grant's relay key.
    /// `engines` are those the host can run now: GPT-Live only once its
    /// WebRTC runtime is made.
    struct AudioBridge: Codable, Equatable {
        var url: String
        var version: Int
        var engines: [String]
    }

    /// Everything a Watch call to GPT-Live through the host's audio bridge
    /// needs, built on the iPhone: the grant (audio, and jobs for the
    /// delegations as the user allows), and what the phone's GPT-Live call
    /// would start with.
    struct BridgeSession: Codable, Equatable {
        var engine: String
        var grant: DirectToolGrant
        /// Conduit's rules, persona and memory for the call as
        /// zlib-compressed UTF-8: they can be long.
        var briefing: Data
        /// The briefing's size before compression, for the log.
        var briefingBytes: Int
        var greeting: String?
        var voice: String?
        /// The profile's spoken end phrases: the user saying one ends the
        /// call, as on the iPhone. Nil from an older iPhone.
        var endPhrases: [String]? = nil
        /// A call from Hermes the Watch answered opens with this turn, as
        /// the phone's does (designs/hermes-calls-watch.md); nil for any
        /// other call, and from an older iPhone.
        var openingTurn: String? = nil
    }

    /// Everything a Watch call to Grok needs, built on the iPhone. The
    /// Watch runs the conversation as it runs Gemini's (the same setup,
    /// functions and tools), but xAI's session is held by the Hermes host,
    /// on its xAI sign-in, and reached through the grant's audio bridge.
    struct GrokSession: Codable, Equatable {
        /// `DirectSetup` as zlib-compressed JSON.
        var setup: Data
        var setupBytes: Int
        var voice: String?
        var openingPrompt: String?
        /// Opens the audio bridge, and carries the call's lookups and jobs.
        var grant: DirectToolGrant
        /// The profile's spoken end phrases: the user saying one ends the
        /// call, as on the iPhone. Nil from an older iPhone.
        var endPhrases: [String]? = nil
    }

    /// Everything a Watch call to Local Live needs, built on the iPhone: the
    /// grant that opens the host's audio bridge, where the host relays the
    /// Watch's session to the user's speech server and answers its turns in
    /// a Hermes chat. No setup: the speech server's model is Hermes.
    struct LocalLiveCall: Codable, Equatable {
        var grant: DirectToolGrant
        /// What the speech server says once the call is ready, resolved
        /// from the greeting setting as the iPhone's call does; nil says
        /// nothing.
        var greeting: String?
        /// The profile's spoken end phrases: the user saying one ends the
        /// call, as on the iPhone.
        var endPhrases: [String]? = nil
    }

    /// A date that may arrive as Unix seconds, an ISO string, or not at all.
    /// The synthesized `.iso8601` strategy throws on a number, and a throw in
    /// a `try?` chain silently became an expired 1970 date.
    static func flexibleDate(_ value: Any?) -> Date? {
        if value == nil || value is NSNull { return nil }
        if let number = value as? Double { return Date(timeIntervalSince1970: number) }
        if let number = value as? Int { return Date(timeIntervalSince1970: Double(number)) }
        if let stamp = value as? String {
            if let seconds = Double(stamp) { return Date(timeIntervalSince1970: seconds) }
            return ISO8601DateFormatter().date(from: stamp)
        }
        return nil
    }

    /// One JSON value, for payloads that must survive a Codable round trip
    /// without a declared shape — a tool's parameter schema, for instance.
    enum AnyJSON: Codable, Equatable {
        case string(String)
        case number(Double)
        case bool(Bool)
        case object([String: AnyJSON])
        case array([AnyJSON])
        case null

        /// Lifts a plain Swift value from JSONSerialization into AnyJSON.
        init(_ any: Any) {
            switch any {
            case is NSNull: self = .null
            case let b as Bool: self = .bool(b)
            case let d as Double: self = .number(d)
            case let i as Int: self = .number(Double(i))
            case let s as String: self = .string(s)
            case let o as [String: Any]: self = .object(o.mapValues { AnyJSON($0) })
            case let a as [Any]: self = .array(a.map { AnyJSON($0) })
            default: self = .null
            }
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() { self = .null }
            else if let b = try? c.decode(Bool.self) { self = .bool(b) }
            else if let d = try? c.decode(Double.self) { self = .number(d) }
            else if let s = try? c.decode(String.self) { self = .string(s) }
            else if let o = try? c.decode([String: AnyJSON].self) { self = .object(o) }
            else if let a = try? c.decode([AnyJSON].self) { self = .array(a) }
            else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not JSON") }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .null: try c.encodeNil()
            case .bool(let b): try c.encode(b)
            case .number(let d): try c.encode(d)
            case .string(let s): try c.encode(s)
            case .object(let o): try c.encode(o)
            case .array(let a): try c.encode(a)
            }
        }

        /// The plain Swift value JSONSerialization wants.
        var value: Any {
            switch self {
            case .null: return NSNull()
            case .bool(let b): return b
            case .number(let d): return d
            case .string(let s): return s
            case .object(let o): return o.mapValues { $0.value }
            case .array(let a): return a.map { $0.value }
            }
        }
    }

    /// The setup's long part. Function declarations travel as their JSON:
    /// their parameter schemas aren't Codable.
    struct DirectSetup: Codable, Equatable {
        var systemInstruction: String
        var functions: [Data]
    }

    /// The front model's setup, carried from the iPhone through the grant to
    /// the Watch's start frame. The iPhone builds it with
    /// `LocalLiveProtocol.agentConfigure`, so it arrives as
    /// `{"type","instructions","tools"}` with tools as JSON objects; each is
    /// re-encoded as `Data` to match how declarations travel everywhere else.
    struct DirectAgent: Codable, Equatable {
        var instructions: String
        var functions: [Data]

        private enum CodingKeys: String, CodingKey {
            case instructions, tools
        }

        init(instructions: String, functions: [Data]) {
            self.instructions = instructions
            self.functions = functions
        }

        // Explicit: synthesis leaves the tools as base64, and the wire wants
        // them as JSON objects — the shape agentConfigure sends.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(instructions, forKey: .instructions)
            var tools = c.nestedUnkeyedContainer(forKey: .tools)
            for function in functions {
                let parsed = (try? JSONSerialization.jsonObject(with: function)) as? [String: Any] ?? [:]
                try tools.encode(AnyJSON.object(parsed.mapValues { AnyJSON($0) }))
            }
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            instructions = try c.decode(String.self, forKey: .instructions)
            // Decode as AnyJSON first: a container advances only after a
            // successful decode, so a `try?` on [String: AnyJSON] would leave
            // a null or scalar entry unconsumed and isAtEnd false forever.
            var collected: [Data] = []
            var tools = try c.nestedUnkeyedContainer(forKey: .tools)
            while !tools.isAtEnd {
                guard let element = try? tools.decode(AnyJSON.self) else { break }
                guard case .object(let object) = element, !object.isEmpty else { continue }
                if let data = try? JSONSerialization.data(withJSONObject: object.mapValues { $0.value }) {
                    collected.append(data)
                }
            }
            functions = collected
        }
    }

    /// A function call from Gemini, for the iPhone's tool bridge to run.
    struct DirectToolCall: Codable, Equatable {
        var id: String
        var name: String
        var arguments: [String: String]
        /// What the user last said in the call, and which of their turns
        /// it was: a change to what they keep on the iPhone takes their
        /// own yes, which the iPhone can't hear on a Watch call. Nil from
        /// an older Watch app.
        var userWords: String? = nil
        var userTurn: Int? = nil
    }

    /// What the tool bridge asks the call to send Gemini, as on the iPhone.
    enum DirectOutgoing: Codable, Equatable {
        /// `fallback` is said instead, as a text turn, when the call can't
        /// be answered any more (a new connection took over meanwhile), as
        /// the iPhone's call does.
        case toolResponse(id: String, name: String, result: [String: String], scheduling: String?, fallback: String?)
        /// Sent as a text turn once nobody is speaking.
        case textWhenIdle(String)
        /// Kept by the model without a reply, sent once nobody is speaking.
        case contextWhenIdle(String)
        /// The model said goodbye: end once it has played.
        case endConversation
    }

    /// The iPhone's answer to a tool call or a job poll.
    struct DirectToolResult: Codable, Equatable {
        var outgoing: [DirectOutgoing]
        /// Voice jobs still running on Hermes (the phone's count, so jobs
        /// started elsewhere count too): the Watch asks again while there
        /// are any.
        var runningJobs: Int
        /// The settled jobs whose outcome a `textWhenIdle` above says: the
        /// iPhone counts it told once the Watch has it, so the Watch keeps
        /// it on list_jobs until the model says it (#1210). Nil from an
        /// older iPhone app.
        var newsJobs: [DirectNewsJob]? = nil
    }

    /// A settled job and the text update that carries its outcome.
    struct DirectNewsJob: Codable, Equatable {
        var text: String
        var jobID: String
        var title: String
        var status: String
    }

    /// One settled line of a Watch call's transcript.
    struct DirectTurn: Codable, Equatable {
        enum Role: String, Codable {
            case user
            case assistant
        }
        var role: Role
        var text: String
        var at: Date
    }

    /// A job a Watch call started through the push relay.
    struct DirectJob: Codable, Equatable {
        var jobID: String
        var title: String
        /// The job's Hermes chat, once the host named it.
        var sessionID: String?
        var startedAt: Date
    }

    /// The jobs a Watch call started through the relay, in order, from the
    /// start answers and the job news.
    struct DirectJobLog: Equatable {
        private(set) var jobs: [DirectJob] = []

        mutating func started(jobID: String, title: String, at: Date = Date()) {
            guard !jobID.isEmpty, !jobs.contains(where: { $0.jobID == jobID }) else { return }
            jobs.append(.init(jobID: jobID, title: title.isEmpty ? "Hermes job" : title, sessionID: nil, startedAt: at))
        }

        /// News names the job's chat; a job first heard of here (its start
        /// answer was lost) is kept from now.
        mutating func heard(jobID: String, title: String, sessionID: String?, at: Date = Date()) {
            started(jobID: jobID, title: title, at: at)
            guard let index = jobs.firstIndex(where: { $0.jobID == jobID }) else { return }
            if let sessionID, !sessionID.isEmpty { jobs[index].sessionID = sessionID }
            if !title.isEmpty, jobs[index].title == "Hermes job" { jobs[index].title = title }
        }

        mutating func reset() { jobs = [] }
    }

    /// A finished Watch call, queued to the iPhone to save in voice
    /// history whenever Conduit next runs there.
    struct DirectTranscript: Codable, Equatable {
        /// Names the saved call, so a transcript delivered twice is saved once.
        var callUUID: String
        var startedAt: Date
        var endedAt: Date
        var turns: [DirectTurn]
        /// The engine the call ran on; nil for Gemini.
        var engine: String? = nil
        /// The jobs the call started through the push relay, for the saved
        /// call's "Started a background job" lines. Nil from an older Watch.
        var jobs: [DirectJob]? = nil

        /// The newest turns whose text fits `bytes` of UTF-8: a queued
        /// transfer is meant for small payloads (Japanese or Chinese text
        /// takes three bytes a character), and a long call keeps its end.
        static let maxTextBytes = 40_000

        /// How many of the oldest turns a running call drops so the rest
        /// fit `bytes`, as the saved call would keep them: a long call
        /// holds no more on the Watch than it can send. Turns from
        /// `protected` on (a line still open) stay, whatever their size,
        /// and so does the newest, which `capped` clips rather than drops.
        static func overflow(_ turns: [DirectTurn], bytes: Int = maxTextBytes, protected: Int? = nil) -> Int {
            var total = turns.reduce(0) { $0 + $1.text.utf8.count }
            let limit = max(0, min(protected ?? turns.count, turns.count - 1))
            var dropped = 0
            while total > bytes, dropped < limit {
                total -= turns[dropped].text.utf8.count
                dropped += 1
            }
            return dropped
        }

        static func capped(_ turns: [DirectTurn], bytes: Int = maxTextBytes) -> [DirectTurn] {
            var kept: [DirectTurn] = []
            var total = 0
            for turn in turns.reversed() {
                total += turn.text.utf8.count
                if total > bytes {
                    // A newest turn too long on its own keeps its opening,
                    // so a call is never saved empty.
                    if kept.isEmpty {
                        var clipped = turn
                        clipped.text = clippedPrefix(turn.text, bytes: bytes)
                        if !clipped.text.isEmpty { kept.append(clipped) }
                    }
                    break
                }
                kept.append(turn)
            }
            return kept.reversed()
        }

        /// The longest whole-character opening of `text` within `bytes` of UTF-8.
        static func clippedPrefix(_ text: String, bytes: Int) -> String {
            var used = 0
            var end = text.startIndex
            for index in text.indices {
                let size = text[index].utf8.count
                if used + size > bytes { break }
                used += size
                end = text.index(after: index)
            }
            return String(text[..<end])
        }
    }

    /// Control messages, both directions.
    enum Message: Codable, Equatable {
        // Watch → iPhone
        /// A finished call's summary, as one JSON line for the iPhone's log.
        case report(String)
        /// Any other Watch events, as JSON lines for the iPhone's log,
        /// joined by newlines (WatchCallLogBatch): one line from an older
        /// Watch.
        case note(String)
        /// A Watch call to Gemini Live wants its session. `ring`: the call
        /// from Hermes it answers (designs/hermes-calls-watch.md), so it
        /// opens with what Hermes called about. `profile`, on every start:
        /// the bot the user tapped on the Watch's Home (a profile of the
        /// iPhone's dashboard); nil for the hands-free profile, as from an
        /// older Watch.
        case directStart(callID: UInt32, version: Int, ring: String? = nil, provider: DirectLiveProvider? = nil, profile: String? = nil)
        /// A new single-use token for the call's next connection.
        case directToken(callID: UInt32)
        case directTool(callID: UInt32, call: DirectToolCall)
        /// Gemini withdrew these calls (the user interrupted).
        case directToolCancel(callID: UInt32, ids: [String])
        /// While the call's jobs run: anything to tell the user?
        case directPoll(callID: UInt32)
        /// The call ended; queued, so it arrives even if the iPhone is
        /// asleep right now.
        case directEnd(callID: UInt32, transcript: DirectTranscript)
        /// A new tool grant, before the call's runs out; Hermes moves the
        /// jobs of `carryJobsFrom` (the call's grant with jobs) to it.
        case directGrant(callID: UInt32, carryJobsFrom: String? = nil)
        /// A Watch call through the host's audio bridge (GPT-Live) wants
        /// its grant and briefing.
        case bridgeStart(callID: UInt32, version: Int, engine: String, ring: String? = nil, profile: String? = nil)
        /// A Watch call to Grok wants its setup and the grant that opens
        /// the host's audio bridge.
        case grokStart(callID: UInt32, version: Int, ring: String? = nil, profile: String? = nil)
        /// A Watch call to Local Live wants the grant that opens the host's
        /// audio bridge. Calls from Hermes don't ring a Watch on Local Live.
        case localLiveStart(callID: UInt32, version: Int, ring: String? = nil, profile: String? = nil)
        /// The Watch's own PushKit token, which calls from Hermes ring on
        /// (designs/hermes-calls-watch.md); nil once it has none. Queued, so
        /// it reaches a sleeping iPhone. `key`: the Watch's handoff key,
        /// base64url, which seals an answered call's start and session at
        /// the relay (HermesRingHandoff); nil from an older Watch. `engine`:
        /// the voice an answered call starts with (a WatchCallVoices.Voice
        /// raw value), sent again when it changes: the Watch rings only
        /// while it can start; nil from an older Watch. `phoneHeadset`:
        /// the Watch can leave an answered call on the iPhone's headset
        /// and control it from its call screen (`callOnPhone`); nil from
        /// an older Watch, which can't.
        case callsToken(token: String?, key: String? = nil, engine: String? = nil, phoneHeadset: Bool? = nil)
        // iPhone → Watch
        /// Why the iPhone can't serve the call, as the Watch shows it.
        case callRefused(callID: UInt32, reason: String)
        /// The answer to `directStart`; a refusal comes as `callRefused`.
        case directSession(callID: UInt32, session: DirectSession)
        /// The answer to `directToken`; a refusal comes as `callRefused`.
        case directTokenIssued(callID: UInt32, token: DirectToken)
        /// The answer to `directTool` and `directPoll`.
        case directToolResult(callID: UInt32, result: DirectToolResult)
        /// The answer to `directGrant`; a refusal comes as `callRefused`.
        case directGrantIssued(callID: UInt32, grant: DirectToolGrant)
        /// The answer to `bridgeStart`; a refusal comes as `callRefused`.
        case bridgeSession(callID: UInt32, session: BridgeSession)
        /// The answer to `grokStart`; a refusal comes as `callRefused`.
        case grokSession(callID: UInt32, session: GrokSession)
        /// The answer to `localLiveStart`; a refusal comes as `callRefused`.
        case localLiveSession(callID: UInt32, call: LocalLiveCall)
        /// The answer to a start for a call from Hermes answered on the
        /// Watch while the iPhone has a headset on (#1204): the iPhone
        /// answered its own ring, so the voice plays on the headset, and
        /// the Watch's call screen keeps Mute and End (HermesRingControl).
        case callOnPhone(callID: UInt32)
    }

    static func encode(_ message: Message) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(message) else { return [:] }
        return [messageKey: data]
    }

    static func decode(_ dictionary: [String: Any]) -> Message? {
        guard let data = dictionary[messageKey] as? Data else { return nil }
        return try? JSONDecoder().decode(Message.self, from: data)
    }
}

enum WatchVoiceMain {
    /// Runs `work` on the main queue, in the order calls were made: a
    /// message must not overtake the one sent before it, and
    /// separate Task hops to the main actor don't promise their order.
    static func async(_ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated(work) }
    }

    /// A timer on the main run loop's common modes. A scheduled timer
    /// fires in the default mode only, so it stops while the user
    /// scrolls, and the pause would read as a link stall or a suspension.
    static func timer(every interval: TimeInterval, repeats: Bool, _ block: @escaping @Sendable (Timer) -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats, block: block)
        timer.tolerance = tolerance(for: interval)
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// How late a timer may fire, so the system can group its wakeups
    /// with others': a tenth of an interval of a second or more (a call's
    /// 1 s tick may come at 1.1 s, a 20 s ping at 22 s). A shorter one
    /// paces the call's microphone audio and stays exact.
    static func tolerance(for interval: TimeInterval) -> TimeInterval {
        interval >= 1 ? interval / 10 : 0
    }
}
