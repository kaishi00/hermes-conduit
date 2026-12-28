//
//  WatchGuestLiveSound.swift
//  Conduit Watch
//
//  The microphone and speaker of a guest's Live call, set up as the
//  wearer's own GPT-Live call is (WatchBridgeCallModel, which says why):
//  the play-and-record session activated asynchronously and again every
//  25 s, and half duplex, since the Watch can't cancel its own echo. The
//  link carries the voice as one stream, silence included: only its speech
//  plays.
//

import AVFAudio
import Foundation

extension WatchBridgeSocket: WatchGuestLiveLine {}

@MainActor
final class WatchGuestCallSound: WatchGuestLiveSound {
    var onCapture: (([Int16]) -> Void)?
    var onPaused: ((Bool) -> Void)?

    private typealias Owner = WatchBridgeCallModel
    private let audio = WatchAudio()
    private var running = false
    /// When the activation now running began. One that never returns stops counting after a while, or it
    /// would swallow every later tap (WatchBridgeCallModel.restartAudio).
    private var activatingSince: TimeInterval?
    private var activating: Bool { activatingSince.map { now - $0 < Owner.reactivationTimeout } ?? false }
    private var lastActivation: TimeInterval = 0
    private var resumes = 0
    /// A tenth of a second goes at a time.
    private var microphone = WatchGuestMicrophone(batch: Int(WatchBridgeCallModel.captureRate * WatchBridgeCallModel.flushInterval))
    private var speaking = false
    private var dropping = false
    private var lastLoud: TimeInterval?
    private var playbackEnded: TimeInterval?
    private var leadIn: [Int16] = []

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func start() async -> String? {
        running = true
        guard await WatchAudio.requestPermission() else { return "no_microphone" }
        guard running else { return "no_sound" }
        let on = await activate()
        guard running else {
            letGo()
            return "no_sound"
        }
        guard on else { return "no_sound" }
        audio.onCapture = { [weak self] samples, _ in
            guard let self else { return }
            self.captured(samples, self.audio.recorded)
        }
        audio.onDrained = { [weak self] in self?.playbackEnded = self?.now }
        audio.onInterruption = { [weak self] began in self?.interrupted(began) }
        do {
            try audio.start(options: WatchAudio.Options(activatesSession: false), playbackRate: Owner.playbackRate)
            return nil
        } catch {
            return "no_sound"
        }
    }

    private func activate() async -> Bool {
        let began = now
        activatingSince = began
        defer { if activatingSince == began { activatingSince = nil } }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setWatchCallCategory()
            let on = try await session.activate(options: [])
            if on { lastActivation = now }
            return on
        } catch {
            return false
        }
    }

    private func letGo() {
        // The wearer's own call, or this guest's next one, may have it by now.
        guard !WatchGuestLiveCall.isAnyOn, !WatchVoiceCall.shared.isActive, !HermesWatchCalls.shared.holdsCall else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    /// The voice from the speaker must never read as the guest.
    private var held: Bool {
        if speaking || audio.isPlaying { return true }
        return playbackEnded.map { now - $0 < Owner.echoTail } ?? false
    }

    private func captured(_ samples: [Int16], _ recorded: WatchGuestMicrophone.Recorded) {
        guard running, !held else { return microphone.drop() }
        switch microphone.heard(samples, recorded, tapWouldBeSince: audio.tapWouldBeSince) {
        case .sends(let ready): onCapture?(ready)
        case .dropped(freshTap: true): audio.renewTap()
        case .waits, .dropped: break
        }
    }

    func play(_ samples: [Int16]) {
        guard running, !samples.isEmpty else { return }
        let loud = samples.contains { abs(Int($0)) > Owner.speechPeak }
        let quietBefore = lastLoud.map { now - $0 } ?? .infinity
        if loud { lastLoud = now }
        let quiet = lastLoud.map { now - $0 } ?? .infinity
        if dropping {
            // Hushed: the rest of this stretch of speech is dropped, the next is heard.
            if quietBefore > Owner.speechGap {
                dropping = false
            } else {
                if quiet > Owner.speechGap { dropping = false }
                return
            }
        }
        if speaking {
            audio.enqueue(samples, sampleRate: Owner.playbackRate)
            if quiet > Owner.speechGap { speaking = false }
            return
        }
        guard loud else {
            leadIn.append(contentsOf: samples)
            let keep = Int(Owner.playbackRate * Owner.leadIn)
            if leadIn.count > keep { leadIn.removeFirst(leadIn.count - keep) }
            return
        }
        speaking = true
        audio.enqueue(leadIn + samples, sampleRate: Owner.playbackRate)
        leadIn = []
    }

    func forget() { microphone.forget(at: now) }

    func hush() {
        guard speaking || audio.isPlaying else { return }
        audio.stopPlayback()
        dropping = speaking
        speaking = false
        playbackEnded = now
    }

    private func interrupted(_ began: Bool) {
        guard running else { return }
        if began {
            microphone.drop()
            audio.stopPlayback()
            speaking = false
            onPaused?(true)
        } else {
            resume()
        }
    }

    func resume() {
        guard running, !activating else { return }
        resumes += 1
        let mine = resumes
        Task {
            let on = await activate()
            guard running else { return letGo() }
            // One that hung and came back late: a later one has the microphone and the speaker.
            guard resumes == mine else { return }
            // Still taken: the tap that brings it back stays on screen.
            guard on, (try? audio.start(options: WatchAudio.Options(activatesSession: false), playbackRate: Owner.playbackRate)) != nil else { return }
            onPaused?(false)
        }
    }

    func tick() {
        guard running else { return }
        audio.checkPlayback()
        if speaking, !audio.isPlaying, let lastLoud, now - lastLoud >= Owner.silentStretch {
            speaking = false
            playbackEnded = now
        }
        // Not before the first one, which waits for the permission.
        guard lastActivation > 0, !activating, now - lastActivation >= Owner.reactivateEvery else { return }
        // One that failed is tried again after the same while, not every second.
        lastActivation = now
        Task {
            _ = await activate()
            if !running { letGo() }
        }
    }

    func stop() {
        guard running else { return }
        running = false
        microphone.drop()
        audio.onCapture = nil
        audio.onDrained = nil
        audio.onInterruption = nil
        audio.stop(deactivating: false)
        letGo()
    }
}
