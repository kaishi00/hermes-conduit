//
//  GradiumLiveProtocol.swift
//  Conduit and the Conduit Watch app
//
//  Wire format for Gradium speech-to-speech translation (Interpreter).
//  Conduit sends one setup frame naming the target language and voice,
//  then 24 kHz PCM16 microphone audio as base64; Gradium answers with
//  translated text frames and 48 kHz PCM16 audio frames, both base64.
//  Decoded into the same events Gemini Live's session produces, so one
//  conversation controller drives Interpreter unchanged. Pure
//  encode/decode, so every message shape is unit-testable.
//

import Foundation

enum GradiumLiveProtocol {
    /// Gradium's S2S target languages.
    static let targetLanguages = ["en", "fr", "de", "es", "pt"]
    static let defaultTargetLanguage = "en"
    /// Sample rates Gradium's S2S speaks: 24 kHz in, 48 kHz out.
    static let inputSampleRate: Double = 24_000
    static let outputSampleRate: Double = 48_000
    /// One microphone frame is 80 ms at 24 kHz: 1920 samples, 3840 bytes.
    static let inputFrameSamples = 1920
    static let inputFrameBytes = inputFrameSamples * 2

    // MARK: Client → server

    /// The session's setup. The host's relay sends this first frame on
    /// Conduit's behalf (voice and target language are host config), so
    /// Conduit itself sends only audio frames.
    static func setupFrame(voiceID: String, targetLanguage: String) -> [String: Any] {
        [
            "type": "setup",
            "model_name": "s2s-translate",
            "stt_model_name": "stt-translate",
            "tts_model_name": "default",
            "input_format": "pcm",
            "output_format": "pcm",
            "voice_id": voiceID,
            "json_config": ["target_language": targetLanguage],
        ]
    }

    /// One microphone chunk as its Gradium frame.
    static func audioFrame(_ pcm16: Data) -> [String: Any] {
        ["type": "audio", "audio": pcm16.base64EncodedString()]
    }

    /// The end of the user's speech, so Gradium flushes the translation.
    static func endOfStreamFrame() -> [String: Any] {
        ["type": "end_of_stream"]
    }

    static func jsonData(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    // MARK: Server → client

    /// One Gradium frame decoded for the shared controller: the session
    /// is ready once Gradium answers `ready`; translated text reads as
    /// the model's output transcription; audio joins the reply at
    /// 48 kHz; `error` ends the session with Gradium's own words.
    static func decode(_ data: Data) -> [GeminiLiveProtocol.ServerEvent] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return [] }
        switch type {
        case "ready":
            return [.setupComplete]
        case "audio":
            guard let base64 = object["audio"] as? String,
                  let pcm = Data(base64Encoded: base64), !pcm.isEmpty else { return [] }
            return [.audio(pcm, sampleRate: outputSampleRate)]
        case "text":
            guard let text = object["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
            return [.outputTranscription(text)]
        case "error":
            let message = (object["message"] as? String) ?? "Gradium refused the Interpreter session."
            return [.failed(message)]
        default:
            // `log` and anything new: ignored, like unknown fields elsewhere.
            return []
        }
    }
}
