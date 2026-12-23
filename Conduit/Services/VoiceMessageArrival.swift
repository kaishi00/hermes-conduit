//
//  VoiceMessageArrival.swift
//  Conduit
//
//  A voice message Hermes writes out when it arrives (issue 5291): the
//  recording goes up once, as the file its chat keeps, and the plugin takes
//  it from there. Hermes writes the words and sends the message itself, as
//  its Telegram bot does with a voice note, so the phone may be locked by
//  then. The plugin's routes are its dashboard/api/voice_messages.py; a
//  Hermes without them gets the message as before.
//

import AVFoundation
import Foundation

enum VoiceMessageArrival {
    static let capability = "voice-messages"
    static let path = "/api/plugins/conduit_push/voice-messages"
    /// How many times a hand-over nothing answered is made again. Its id
    /// keeps it one message.
    static let handOverTries = 4
    /// How many questions in a row may go unanswered (the phone off the
    /// network, Hermes restarting) before nobody can say what became of it.
    static let unansweredLimit = 60
    /// How many times to ask in all, about half an hour, before a Hermes
    /// that is still writing is given up on.
    static let askedLimit = 680

    struct Message {
        let id: String
        let sessionID: String
        /// The recording on Hermes' machine, and its reference in the prompt.
        let file: String
        let reference: String
        let seconds: TimeInterval
        let busy: BusyInputMode
        /// Where it was sent from, for its turn's line (TurnSurface).
        let surface: [String: Any]?

        var body: [String: Any] {
            var body: [String: Any] = [
                "id": id, "session_id": sessionID, "path": file, "ref": reference,
                "seconds": seconds, "busy": busy.rawValue,
            ]
            if let surface { body["turn_surface"] = surface }
            return body
        }
    }

    /// What Hermes sent.
    struct Sent: Equatable {
        /// What went into the chat: the whole message, or the words alone
        /// when a running reply took them.
        let text: String
        let outcome: PromptSubmissionOutcome
        let admissionID: String?

        /// The running reply took the words, without the recording.
        var tookWordsAlone: Bool { outcome == .steered || outcome == .redirected }

        /// What its bubble says: the message without its file's reference.
        var bubbleText: String {
            guard !tookWordsAlone else { return text }
            if let start = text.range(of: "[Voice message, ") { return String(text[start.lowerBound...]) }
            guard text.hasPrefix("@file:"), let end = text.firstIndex(of: "\n") else { return text }
            return text[end...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Nobody can say whether it went: it may be in the chat.
    struct UnconfirmedError: LocalizedError {
        var errorDescription: String? { VoiceMessageRecorder.mayAlreadyBeInTheChatNote }
    }

    /// Hands the message over and waits for its words. Nil when Hermes
    /// didn't send it, for the caller to send it as before: it can't, won't
    /// for now, or its chat refused the turn. Throws `UnconfirmedError` when
    /// it may have gone, another dashboard on screen by now included
    /// (`reachable` false): Hermes has it, and what became of it isn't heard
    /// here.
    @MainActor
    static func send(
        _ message: Message,
        reachable: () -> Bool = { true },
        route: (String) -> String = { $0 },
        wait: (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        request: (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]
    ) async throws -> Sent? {
        var answer: [String: Any] = [:]
        var attempt = 1
        while true {
            do {
                answer = try await request(route(path), "POST", message.body)
                break
            } catch {
                // Never sent, unless an earlier try may have been taken: a
                // refusal of this one says nothing about that.
                guard wasUnanswered(error) || attempt > 1 else { return nil }
                guard attempt < handOverTries, reachable() else { throw UnconfirmedError() }
                await wait(.seconds(attempt))
                guard reachable() else { throw UnconfirmedError() }
                attempt += 1
            }
        }
        var asked = 0
        var unanswered = 0
        while true {
            switch answer["state"] as? String {
            case "writing":
                guard asked < askedLimit else { throw UnconfirmedError() }
            case "failed":
                return nil
            case "sent":
                let admission = answer["admission_id"] as? String
                return Sent(
                    text: answer["text"] as? String ?? "",
                    outcome: PromptSubmissionOutcome(gatewayStatus: answer["status"] as? String),
                    admissionID: admission?.isEmpty == false ? admission : nil
                )
            default:
                throw UnconfirmedError()
            }
            await wait(asked < 80 ? .milliseconds(700) : .seconds(3))
            asked += 1
            guard reachable() else { throw UnconfirmedError() }
            do {
                answer = try await request(route("\(path)/\(message.id)"), "GET", nil)
                unanswered = 0
            } catch {
                // Hermes restarted meanwhile: it no longer knows the
                // message, which may have gone just before.
                if case .http(404, _)? = error as? DashboardTicketBridgeError { throw UnconfirmedError() }
                unanswered += 1
                guard unanswered < unansweredLimit else { throw UnconfirmedError() }
            }
        }
    }

    /// Whether a request left the phone.
    @MainActor
    private final class Departure {
        var isPast = false
    }

    /// Asks Hermes natively, like a read: the page iOS suspends soon after
    /// the phone is locked doesn't hold it up. A hand-over is asked again
    /// only from `send`, which counts the tries.
    @MainActor
    static func ask(
        _ bridge: DashboardTicketBridge, path: String, method: String, body: [String: Any]?
    ) async throws -> [String: Any] {
        let departure = Departure()
        do {
            return try await bridge.requestJSON(
                path: path, method: method, body: body, readsOnly: true, retriesDroppedRead: method == "GET",
                beforeSend: { departure.isPast = true }
            )
        } catch DashboardTicketBridgeError.notReady where departure.isPast {
            // It went out, and the bridge was let go or its page stalled
            // before the answer: Hermes may have taken it.
            throw DashboardTicketBridgeError.http(status: 0, detail: "")
        }
    }

    /// Nothing said what became of the call, so it may have been taken.
    static func wasUnanswered(_ error: Error) -> Bool {
        switch error as? DashboardTicketBridgeError {
        case .http(let status, _)?:
            return status == 0 || status == 408 || status == 502 || status == 504
        case .notReady?, .signInRequired?:
            return false
        default:
            return true
        }
    }

    /// The recording as Hermes' transcription takes it, for a message Hermes
    /// didn't write out itself.
    @MainActor
    static func audio(at url: URL) async -> VoiceCapturedAudio? {
        let rate = HermesDictationRecognizer.sampleRate
        let pcm = await Task.detached(priority: .userInitiated) { () -> Data? in
            guard let file = try? AVAudioFile(forReading: url),
                  let output = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384) else { return nil }
            let converter = DictationAudioConverter(output: output)
            var pcm = Data()
            while file.framePosition < file.length {
                // Part of it would pass for all of its words.
                guard (try? file.read(into: buffer)) != nil else { return nil }
                guard buffer.frameLength > 0 else { break }
                guard let converted = converter.convert(buffer), let channel = converted.floatChannelData?[0] else { continue }
                pcm.append(VoicePCMEncoding.encode(channel, count: Int(converted.frameLength)).data)
            }
            return pcm.isEmpty ? nil : pcm
        }.value
        guard let pcm else { return nil }
        return VoiceCapturedAudio.dictation(pcm16: pcm, sampleRate: rate)
    }
}
