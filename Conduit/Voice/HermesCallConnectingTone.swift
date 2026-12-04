//
//  HermesCallConnectingTone.swift
//  Conduit
//
//  A soft repeating tone on an answered call from Hermes while it opens:
//  Conduit opens the call's chat and its voice after the answer, which can
//  take seconds on a busy host (a 7 s history read on 2026-12-03), and a
//  call that stays silent all that time sounds dead, so people hang up
//  before the voice speaks. The tone plays from the moment the call's audio
//  is on until its voice starts opening, and stops on a hang-up or any
//  other end. It stops before the voice opens because a live call's
//  microphone would carry it to the model.
//

import AVFoundation
import Foundation

@MainActor
final class HermesCallConnectingTone {
    static let shared = HermesCallConnectingTone()

    /// One cycle, looped: two soft rising notes, then a rest, every 2 s.
    nonisolated static let notes: [(Double, Double)] = [(440, 0.12), (0, 0.06), (554, 0.16), (0, 1.66)]
    /// Quiet beside speech: it says the call is alive, nothing more.
    nonisolated static let volume: Float = 0.3

    /// Plays the tone; a seam so the start and stop rules are testable
    /// without audio. Returns a stop, or nil when it couldn't play.
    typealias Player = @MainActor () -> (@MainActor () -> Void)?

    private let player: Player
    private var stopPlaying: (@MainActor () -> Void)?
    private var startedAt: Date?
    /// The answered call's voice began opening: the tone is done for this
    /// call, whatever the audio does after (a live microphone would carry
    /// it to the model).
    private var voiceOpened = false

    init(player: @escaping Player = HermesCallConnectingTone.systemPlayer) {
        self.player = player
    }

    var isPlaying: Bool { startedAt != nil }

    /// A call was answered: its tone may play until its voice opens.
    func beginCall() {
        voiceOpened = false
    }

    /// The call's audio is on and its voice hasn't opened yet.
    func start() {
        guard startedAt == nil, !voiceOpened else { return }
        guard let stop = player() else {
            HermesCallTrace.shared.note("Connecting tone not played")
            return
        }
        stopPlaying = stop
        startedAt = Date()
        HermesCallTrace.shared.note("Connecting tone on")
    }

    /// The voice is opening, or the call ended. `reason` is for the trace.
    func stop(_ reason: String) {
        guard let startedAt else { return }
        stopPlaying?()
        stopPlaying = nil
        self.startedAt = nil
        HermesCallTrace.shared.note("Connecting tone off: \(reason)", since: startedAt)
    }

    /// A voice is opening: the tone stops and doesn't start again until
    /// the next answered call.
    func voiceOpening() {
        voiceOpened = true
        stop("voice opening")
    }

    /// Plays on the session CallKit activated (the call's policy), looped.
    static func systemPlayer() -> (@MainActor () -> Void)? {
        guard let audio = try? AVAudioPlayer(data: SynthesizedTone.wav(notes: notes)) else { return nil }
        audio.volume = volume
        audio.numberOfLoops = -1
        guard audio.play() else { return nil }
        return { audio.stop() }
    }
}
