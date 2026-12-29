//
//  LiveCallGap.swift
//  Conduit
//
//  What the user says while a live call reconnects (issue 3874): the
//  provider can't hear it, so the phone keeps the microphone's audio from
//  the drop until the call is back, transcribes it on the device, and the
//  model is given those words. A soft cue says the call dropped, so the
//  user knows it's reconnecting. Every live mode shares it: Gemini, Qwen,
//  Grok and Local Live keep their own capture's chunks, GPT-Live a capture
//  of its own while its WebRTC peer is gone.
//

import AVFAudio
import Foundation
import OSLog

private let liveCallGapLogger = Logger(subsystem: "com.milim.relay", category: "LiveCallGap")

/// The microphone's 16 kHz mono PCM16 from a drop until the call is back.
@MainActor
final class LiveCallGapRecorder {
    static let sampleRate: Double = 16_000
    /// About what a reconnect's three retries can take; older audio past it
    /// is kept, newer dropped, so the start of what they said survives.
    static let maximumSeconds: Double = 60
    /// Shorter than this holds no words worth a transcription.
    static let minimumSeconds: Double = 0.4
    /// A peak under this (about -40 dBFS) is silence or road noise.
    static let speechPeak: Int16 = 330

    private static var maximumBytes: Int { Int(sampleRate * maximumSeconds) * 2 }

    private var pcm = Data()
    private var heardSpeech = false
    private(set) var isRecording = false

    /// Starts keeping audio; a recording already under way goes on.
    func begin() {
        guard !isRecording else { return }
        pcm = Data()
        heardSpeech = false
        isRecording = true
    }

    func append(_ chunk: Data) {
        guard isRecording, pcm.count < Self.maximumBytes else { return }
        let kept = chunk.prefix(Self.maximumBytes - pcm.count)
        pcm.append(kept)
        if !heardSpeech { heardSpeech = Self.peak(of: kept) >= Self.speechPeak }
    }

    /// The audio kept, when it may hold words; recording stops either way.
    func finish() -> VoiceCapturedAudio? {
        guard isRecording else { return nil }
        isRecording = false
        defer { pcm = Data() }
        let duration = Double(pcm.count / 2) / Self.sampleRate
        guard heardSpeech, duration >= Self.minimumSeconds else { return nil }
        return VoiceCapturedAudio(wavData: Self.wav(pcm), pcm16Data: pcm, sampleRate: Self.sampleRate, duration: duration)
    }

    func cancel() {
        isRecording = false
        pcm = Data()
        heardSpeech = false
    }

    nonisolated static func peak(of pcm: Data) -> Int16 {
        var peak: Int16 = 0
        // Whole samples only: an odd trailing byte isn't half a sample.
        pcm.prefix(pcm.count & ~1).withUnsafeBytes { raw in
            for sample in raw.bindMemory(to: Int16.self) {
                let magnitude = sample == .min ? Int16.max : abs(Int16(littleEndian: sample))
                if magnitude > peak { peak = magnitude }
            }
        }
        return peak
    }

    /// A mono 16-bit WAV of 16 kHz PCM.
    nonisolated static func wav(_ pcm: Data) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        let rate = UInt32(sampleRate)
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + pcm.count))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(rate)
        append(rate * 2)
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(pcm.count))
        data.append(pcm)
        return data
    }
}

/// Turns a gap's audio into words on the device.
@MainActor
protocol LiveCallGapTranscribing: AnyObject {
    /// The words, or nil when there were none or none could be had. Must
    /// return promptly once its task is cancelled: the call waits at most
    /// `LiveCallGap.transcriptionWait`.
    func transcribe(_ audio: VoiceCapturedAudio) async -> String?
}

/// Apple's on-device recognizer, only when the user already allowed speech
/// recognition: a call never asks for it mid-drive, and audio never goes to
/// Apple's servers. Without it the model only hears that words were lost.
@MainActor
final class LiveCallGapOnDeviceTranscriber: LiveCallGapTranscribing {
    private let transcriber = AppleOnDeviceSpeechTranscriber()

    func transcribe(_ audio: VoiceCapturedAudio) async -> String? {
        guard case .ready = AppleOnDeviceSpeechTranscriber.currentAvailability() else { return nil }
        do {
            let words = try await transcriber.transcribe(audio).trimmingCharacters(in: .whitespacesAndNewlines)
            // With the person's dictation corrections made (issue 4858).
            return words.isEmpty ? nil : DictationCorrections.apply(words)
        } catch {
            liveCallGapLogger.notice("A call's gap wasn't transcribed: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
    }
}

enum LiveCallGap {
    /// How long the call waits for a gap's transcription before it goes on
    /// without it.
    static let transcriptionWait: Duration = .seconds(5)
    static let quotedCharacters = 1_200

    /// Starts `note`: the user's words, not a result of any work.
    static let notePrefix = "[While the connection was down"

    /// Tells the model what the user said while the call was reconnecting.
    /// Written for the model, so not localized.
    static func note(_ words: String) -> String {
        let quoted = String(words.prefix(quotedCharacters))
            .replacingOccurrences(of: "\"", with: "'")
            // Square brackets would close the note early.
            .replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
        return notePrefix + ", the user said this, as transcribed (it may have small mistakes): \"\(quoted)\". You didn't hear it before. If it needs an answer, answer it now; don't repeat it back.]"
    }

    /// Tells the model the user spoke while the call was down and the words
    /// couldn't be had. Written for the model, so not localized.
    static let lostNote = "[The call's connection to you dropped for a moment. \(WatchRejoin.unheard) If the user seems to be waiting on you, ask what they said.]"

    /// Answers the model closing the call while what they said in a drop is
    /// still on its way to it. Written for the model, so not localized; the
    /// desktop's is NOT_ENDED (endCall.ts).
    static let notEnded = "The call isn't closed yet: what the user said while the connection was down is still to reach you, and comes next. Say nothing about this. Take care of it when it comes; the call then closes by itself."

    /// Answers a goodbye the model hands over while the call stays for what
    /// they said in a drop, which it has already. The desktop's is
    /// GOODBYE_HELD (endCall.ts).
    static let goodbyeHeld = "Nothing went to Hermes for this: the user said goodbye. The call closes by itself once you're done with what they said while the connection was down. Say nothing about this."

    /// Words a later gap's words follow, when the two belong to one rejoin.
    static func joined(_ earlier: String?, _ later: String?) -> String? {
        let words = [earlier, later].compactMap { $0 }.joined(separator: " ")
        return words.isEmpty ? nil : words
    }

    /// Transcribes `audio`, waiting at most `transcriptionWait`.
    @MainActor
    static func words(from audio: VoiceCapturedAudio?, with transcriber: LiveCallGapTranscribing) async -> String? {
        guard let audio else { return nil }
        return await withTaskGroup(of: String?.self) { group in
            group.addTask { @MainActor in await transcriber.transcribe(audio) }
            group.addTask {
                try? await Task.sleep(for: transcriptionWait)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

/// The soft cue a call plays when its connection drops. Made in code, like
/// CarPlay's earcons; quiet, so it reads as a status sound under the road.
@MainActor
final class LiveCallDropCue {
    static let shared = LiveCallDropCue()
    static let notes: [(Double, Double)] = [(587, 0.09), (0, 0.04), (440, 0.14)]
    static let level = 0.28

    private var player: AVAudioPlayer?

    func play() {
        if player == nil { player = try? AVAudioPlayer(data: SynthesizedTone.wav(notes: Self.notes, level: Self.level)) }
        player?.currentTime = 0
        player?.play()
    }
}
