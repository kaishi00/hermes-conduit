//
//  GeminiLiveProtocol.swift
//  Conduit
//
//  Wire format for the Gemini Live API (v1beta BidiGenerateContent) as used
//  by Conduit's Gemini Live voice mode. Pure encode/decode: no sockets, no
//  audio, so every message shape is unit-testable.
//

import Foundation

/// What a live voice conversation sends, in no provider's wire format: each
/// session encodes it for its own server (Gemini Live, Grok Live).
enum LiveVoiceClientMessage: Equatable {
    /// 16 kHz PCM16 mono microphone audio.
    case audio(Data)
    /// The microphone was muted mid-utterance: end the user's turn now.
    case audioStreamEnd
    /// A text turn from the client (a background-job update).
    case textTurn(String)
    /// Context the model keeps without answering it (#363): a turn typed in
    /// the attached chat.
    case contextNote(String)
    /// A still JPEG the user showed the call (the call screen's Camera).
    /// Gemini and Qwen see it with the user's next words; a session that
    /// can't take a picture (Grok Live, Local Live) drops it.
    case image(jpeg: Data)
    /// The answer to a function call.
    case toolResponse(id: String, name: String, result: [String: String], scheduling: GeminiLiveProtocol.Scheduling?)

    /// Microphone audio, which a backed-up connection may drop.
    var isAudio: Bool {
        if case .audio = self { return true }
        return false
    }
}

enum GeminiLiveProtocol {
    /// Used only when the host's token names no model; the notifier picks
    /// the model (CONDUIT_GEMINI_LIVE_MODEL, else Gemini 4 Live).
    static let model = "models/gemini-4-live"
    static let inputSampleRate: Double = 16_000
    static let outputSampleRate: Double = 24_000
    static let inputMimeType = "audio/pcm;rate=16000"

    // MARK: Client → server

    /// Function scheduling for a response to a NON_BLOCKING call.
    enum Scheduling: String {
        /// Wait until the model has finished what it is currently doing.
        case whenIdle = "WHEN_IDLE"
        /// Absorb silently; use later in the conversation.
        case silent = "SILENT"
    }

    /// Whether a model takes a thinking level: Gemini 4 Live and later.
    /// A host that names an older one (`CONDUIT_GEMINI_LIVE_MODEL`) gets
    /// its fast mode, since a thinking setup would be refused there.
    static func modelThinks(_ model: String) -> Bool {
        let name = model.lowercased()
        return !["gemini-2", "gemini-3", "gemini-live-2", "gemini-live-3"].contains { name.contains($0) }
    }

    /// Gemini 4 Live's thinking level. nil (the default) is its fast mode:
    /// 3.8 Live's turnComplete lifecycle, BLOCKING calls and scheduling. A
    /// level runs background reasoning for multi-step tool use and needs
    /// every function NON_BLOCKING, no response scheduling, and the turn's
    /// end read from `interactionStatus` (Google's Gemini 4 Live model page).
    enum ThinkingLevel: String, CaseIterable, Codable, Sendable {
        case low = "LOW"
        case medium = "MEDIUM"
        case high = "HIGH"
    }

    enum FunctionBehavior: String {
        case blocking = "BLOCKING"
        case nonBlocking = "NON_BLOCKING"
    }

    struct FunctionDeclaration {
        let name: String
        let description: String
        /// OpenAPI-subset schema object for the arguments.
        let parameters: [String: Any]
        let behavior: FunctionBehavior

        var json: [String: Any] {
            [
                "name": name,
                "description": description,
                "parameters": parameters,
                "behavior": behavior.rawValue,
            ]
        }
    }

    /// `gemini-4-live` → `models/gemini-4-live`.
    static func qualifiedModel(_ model: String) -> String {
        model.hasPrefix("models/") ? model : "models/" + model
    }

    static func setupMessage(
        model: String = GeminiLiveProtocol.model,
        systemInstruction: String,
        functions: [FunctionDeclaration],
        googleSearch: Bool = true,
        voice: String? = nil,
        thinking: ThinkingLevel? = nil,
        resumptionHandle: String?
    ) -> [String: Any] {
        // Thinking refuses BLOCKING calls.
        let declarations = thinking == nil ? functions : functions.map {
            FunctionDeclaration(name: $0.name, description: $0.description, parameters: $0.parameters, behavior: .nonBlocking)
        }
        var tools: [[String: Any]] = [["functionDeclarations": declarations.map(\.json)]]
        // Gemini's own Google Search answers quick lookups (weather, news,
        // facts) directly instead of sending them through a Hermes job.
        if googleSearch { tools.append(["googleSearch": [String: Any]()]) }
        var sessionResumption: [String: Any] = [:]
        if let resumptionHandle, !resumptionHandle.isEmpty {
            sessionResumption["handle"] = resumptionHandle
        }
        var generationConfig: [String: Any] = ["responseModalities": ["AUDIO"]]
        if let thinking {
            generationConfig["thinkingConfig"] = ["thinkingLevel": thinking.rawValue]
        }
        // No voice leaves Gemini's own default.
        if let voice, !voice.isEmpty {
            generationConfig["speechConfig"] = [
                "voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice]],
            ]
        }
        return [
            "setup": [
                "model": qualifiedModel(model),
                "generationConfig": generationConfig,
                "systemInstruction": [
                    "parts": [["text": systemInstruction]],
                ],
                "tools": tools,
                "realtimeInputConfig": [
                    "automaticActivityDetection": ["disabled": false],
                    // The user's speech always interrupts the model: it must
                    // never talk over the user.
                    "activityHandling": "START_OF_ACTIVITY_INTERRUPTS",
                ],
                // An empty object still opts in: the server then sends
                // resumption handles to reconnect with after a GoAway.
                "sessionResumption": sessionResumption,
                "contextWindowCompression": [
                    "slidingWindow": [String: Any](),
                ],
                "inputAudioTranscription": [String: Any](),
                "outputAudioTranscription": [String: Any](),
            ] as [String: Any],
        ]
    }

    static func audioMessage(pcm16: Data) -> [String: Any] {
        [
            "realtimeInput": [
                "audio": [
                    "mimeType": inputMimeType,
                    "data": pcm16.base64EncodedString(),
                ],
            ],
        ]
    }

    /// Sent when the microphone is muted mid-utterance so the server does
    /// not wait for more audio before it ends the user's turn.
    static func audioStreamEndMessage() -> [String: Any] {
        ["realtimeInput": ["audioStreamEnd": true]]
    }

    /// A still picture as one video frame, the way the Live API takes a
    /// camera's: it joins the conversation without interrupting a reply,
    /// and the model sees it with the user's next turn.
    static func imageMessage(jpeg: Data) -> [String: Any] {
        [
            "realtimeInput": [
                "video": [
                    "mimeType": "image/jpeg",
                    "data": jpeg.base64EncodedString(),
                ],
            ],
        ]
    }

    /// A text turn from the client (used for background-job updates whose
    /// function call is no longer open).
    static func textTurnMessage(_ text: String) -> [String: Any] {
        [
            "clientContent": [
                "turns": [
                    ["role": "user", "parts": [["text": text]]],
                ],
                "turnComplete": true,
            ] as [String: Any],
        ]
    }

    /// Context added to the conversation without asking for a reply:
    /// `turnComplete: false` leaves generation to the user's next turn.
    static func contextNoteMessage(_ text: String) -> [String: Any] {
        [
            "clientContent": [
                "turns": [
                    ["role": "user", "parts": [["text": text]]],
                ],
                "turnComplete": false,
            ] as [String: Any],
        ]
    }

    static func toolResponseMessage(
        id: String,
        name: String,
        result: [String: Any],
        scheduling: Scheduling?
    ) -> [String: Any] {
        var response = result
        var functionResponse: [String: Any] = ["id": id, "name": name]
        if let scheduling {
            // Google's async function-calling examples put scheduling inside
            // `response`; the API's FunctionResponse also defines it as a
            // sibling field. Send both so either reading applies it.
            response["scheduling"] = scheduling.rawValue
            functionResponse["scheduling"] = scheduling.rawValue
        }
        functionResponse["response"] = response
        return [
            "toolResponse": [
                "functionResponses": [
                    functionResponse,
                ],
            ],
        ]
    }

    /// The Gemini Live frame for a client message.
    static func message(for message: LiveVoiceClientMessage) -> [String: Any] {
        switch message {
        case .audio(let pcm16): return audioMessage(pcm16: pcm16)
        case .audioStreamEnd: return audioStreamEndMessage()
        case .textTurn(let text): return textTurnMessage(text)
        case .contextNote(let text): return contextNoteMessage(text)
        case .image(let jpeg): return imageMessage(jpeg: jpeg)
        case .toolResponse(let id, let name, let result, let scheduling):
            return toolResponseMessage(id: id, name: name, result: result, scheduling: scheduling)
        }
    }

    /// Keys sorted: Swift gives each dictionary its own key order, and a
    /// call's tools and instructions must come out byte for byte the same
    /// on every call, or a server's prompt cache can't reuse them (#2669).
    static func encode(_ message: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Server → client

    struct FunctionCall: Equatable, Sendable {
        let id: String
        let name: String
        /// String-valued arguments: numbers as their text, lists and
        /// objects (show_on_screen's cards) as their JSON.
        let arguments: [String: String]

        /// Set (alone) when the call's arguments weren't valid JSON, so
        /// the bridge answers that rather than a missing argument.
        static let invalidArgumentsKey = "_conduit_invalid_arguments"

        var hasInvalidArguments: Bool { arguments[Self.invalidArgumentsKey] != nil }

        static func stringArguments(_ raw: [String: Any]) -> [String: String] {
            var arguments: [String: String] = [:]
            for (key, value) in raw {
                if let string = value as? String {
                    arguments[key] = string
                } else if let number = value as? NSNumber {
                    arguments[key] = number.stringValue
                } else if value is [Any] || value is [String: Any],
                          let data = try? JSONSerialization.data(withJSONObject: value) {
                    arguments[key] = String(decoding: data, as: UTF8.self)
                }
            }
            return arguments
        }
    }

    enum ServerEvent: Equatable, Sendable {
        case setupComplete
        /// Model speech: 16-bit PCM at `sampleRate`.
        case audio(Data, sampleRate: Double)
        case inputTranscription(String)
        case outputTranscription(String)
        /// The user started speaking: stop playback now.
        case interrupted
        case turnComplete
        /// Thinking only: the model finished speaking (a filler, a tool
        /// call's acknowledgement) but keeps working in the background, so
        /// the conversation isn't idle yet. The session sends this in place
        /// of a turnComplete that came while `interactionStatus` was
        /// IN_PROGRESS, and a turnComplete once it turns IDLE.
        case replyPaused
        /// Thinking's `interactionStatus`: false while the model works
        /// (IN_PROGRESS), true once it is IDLE. The session consumes it.
        case interactionIdle(Bool)
        /// Session-made: thinking kept the model "checking" without a
        /// function call (GeminiLiveThinkingStall), so the session goes on
        /// without thinking. One that can start fresh (`onFreshSession`)
        /// does so itself; the Watch rejoins on it.
        case thinkingStalled
        case toolCall([FunctionCall])
        case toolCallCancellation([String])
        case goAway(timeLeft: TimeInterval?)
        case resumptionUpdate(handle: String?, resumable: Bool)
        /// The session's own server refused or failed the call (a provider
        /// whose frames name the failure, like Gradium's `error`), so the
        /// controller ends it with that message rather than hanging.
        case failed(String)
    }

    /// One server frame can carry several events (e.g. audio plus a
    /// transcription plus turnComplete). Unknown fields are ignored.
    static func decode(_ data: Data) -> [ServerEvent] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var events: [ServerEvent] = []
        if object["setupComplete"] != nil {
            events.append(.setupComplete)
        }
        if let content = object["serverContent"] as? [String: Any] {
            if let parts = (content["modelTurn"] as? [String: Any])?["parts"] as? [[String: Any]] {
                for part in parts {
                    guard let inline = part["inlineData"] as? [String: Any],
                          let mime = inline["mimeType"] as? String,
                          mime.hasPrefix("audio/pcm"),
                          let base64 = inline["data"] as? String,
                          let pcm = Data(base64Encoded: base64) else { continue }
                    events.append(.audio(pcm, sampleRate: sampleRate(fromMimeType: mime) ?? outputSampleRate))
                }
            }
            if let text = (content["inputTranscription"] as? [String: Any])?["text"] as? String, !text.isEmpty {
                events.append(.inputTranscription(text))
            }
            if let text = (content["outputTranscription"] as? [String: Any])?["text"] as? String, !text.isEmpty {
                events.append(.outputTranscription(text))
            }
            if content["interrupted"] as? Bool == true {
                events.append(.interrupted)
            }
            // Before turnComplete: the session reads a frame's status first.
            switch content["interactionStatus"] as? String {
            case "IN_PROGRESS": events.append(.interactionIdle(false))
            case "IDLE": events.append(.interactionIdle(true))
            default: break
            }
            if content["turnComplete"] as? Bool == true {
                events.append(.turnComplete)
            }
        }
        if let calls = (object["toolCall"] as? [String: Any])?["functionCalls"] as? [[String: Any]] {
            let parsed = calls.compactMap { call -> FunctionCall? in
                guard let id = call["id"] as? String, let name = call["name"] as? String else { return nil }
                let rawArguments = call["args"] as? [String: Any] ?? [:]
                return FunctionCall(id: id, name: name, arguments: FunctionCall.stringArguments(rawArguments))
            }
            if !parsed.isEmpty { events.append(.toolCall(parsed)) }
        }
        if let ids = (object["toolCallCancellation"] as? [String: Any])?["ids"] as? [String], !ids.isEmpty {
            events.append(.toolCallCancellation(ids))
        }
        if let goAway = object["goAway"] as? [String: Any] {
            events.append(.goAway(timeLeft: duration(goAway["timeLeft"])))
        }
        if let update = object["sessionResumptionUpdate"] as? [String: Any] {
            let handle = (update["newHandle"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            events.append(.resumptionUpdate(handle: handle, resumable: update["resumable"] as? Bool ?? false))
        }
        return events
    }

    /// `audio/pcm;rate=24000` → 24000.
    static func sampleRate(fromMimeType mime: String) -> Double? {
        for parameter in mime.split(separator: ";").dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1)
            guard pair.count == 2,
                  pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "rate",
                  let rate = Double(pair[1].trimmingCharacters(in: .whitespaces)),
                  rate > 0 else { continue }
            return rate
        }
        return nil
    }

    /// Protobuf Duration in JSON: `"10s"`/`"1.5s"`, or `{seconds, nanos}`.
    static func duration(_ value: Any?) -> TimeInterval? {
        if let string = value as? String {
            guard string.hasSuffix("s"), let seconds = Double(string.dropLast()) else { return nil }
            return seconds
        }
        if let object = value as? [String: Any] {
            let seconds = (object["seconds"] as? NSNumber)?.doubleValue
                ?? (object["seconds"] as? String).flatMap(Double.init) ?? 0
            let nanos = (object["nanos"] as? NSNumber)?.doubleValue ?? 0
            return seconds + nanos / 1_000_000_000
        }
        return nil
    }
}
