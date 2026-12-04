//
//  VoiceMessageAudioSource.swift
//  Conduit
//
//  Where a voice message's audio comes from. On a phone it is always the
//  microphone, through an AVAudioEngine tap. Tests (and the voice message
//  UI-test fixture) hand VoiceMessageRecorder a source of their own, so a
//  recording's lifecycle (lock, pause, resume, send) runs without a
//  microphone or anybody's voice.
//

import AVFAudio
import Foundation

@MainActor
protocol VoiceMessageAudioSource: AnyObject {
    /// It records the microphone: it needs permission and the shared audio
    /// session's capture lease.
    var usesMicrophone: Bool { get }
    /// The engine whose configuration changes end a recording, if any.
    var engine: AVAudioEngine? { get }
    /// Starts capturing; `deliver` gets every buffer, on any thread.
    /// Returns the format the buffers come in.
    func start(deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioFormat
    /// Stops capturing until `resume`: no buffers, the microphone is off.
    func pause()
    /// Captures again, into the same recording.
    func resume() throws
    /// Stops for good.
    func stop()
}

/// The microphone, through a fresh AVAudioEngine each recording.
@MainActor
final class MicrophoneVoiceMessageSource: VoiceMessageAudioSource {
    let usesMicrophone = true
    private(set) var engine: AVAudioEngine?
    private let reassert: () throws -> Void

    /// `reassert` re-applies the audio session after a recoverable start
    /// failure, before the one retry.
    init(reassert: @escaping () throws -> Void) {
        self.reassert = reassert
    }

    func start(deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioFormat {
        var format: AVAudioFormat?
        try VoiceAudioEngineRecovery.startFresh(
            rebuild: { stop() },
            reassert: reassert,
            start: { format = try startAttempt(deliver: deliver) }
        )
        guard let format else { throw VoiceAudioInputFormatUnavailable() }
        return format
    }

    private func startAttempt(deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioFormat {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hardwareFormat = input.inputFormat(forBus: 0)
        let nodeOutputFormat = input.outputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0,
              nodeOutputFormat.sampleRate > 0, nodeOutputFormat.channelCount > 0 else {
            throw VoiceAudioInputFormatUnavailable()
        }
        let tapFormat = VoiceAudioEngineRecovery.tapFormat(
            nodeOutput: nodeOutputFormat,
            hardware: hardwareFormat
        )
        input.installTap(onBus: 0, bufferSize: 1_024, format: tapFormat) { buffer, _ in
            deliver(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            throw error
        }
        self.engine = engine
        return tapFormat ?? nodeOutputFormat
    }

    /// The engine stops rendering, so its input (and the microphone) stops;
    /// the tap stays for the resume.
    func pause() {
        engine?.pause()
    }

    func resume() throws {
        guard let engine else { throw VoiceAudioInputFormatUnavailable() }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }
}
