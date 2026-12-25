//
//  GPTLiveAudioLink.swift
//  Conduit
//
//  WebRTC runs in manual-audio mode for GPT-Live: Conduit owns the shared
//  audio session (a conversation lease from VoiceAudioSessionCoordinator)
//  and tells WebRTC when it may use it. That makes Conduit responsible for
//  what the system does to the session mid-call: an interruption (a phone
//  call, Siri, an alarm) deactivates it under WebRTC, and a route change
//  can reset it. The link pauses the call's audio on an interruption, or
//  on a route change whose policy can't be reapplied (another sound holds
//  the session), and resumes it when the interruption ends or the app
//  becomes active again. A pause never ends the call (#376).
//

import AVFAudio
import Foundation
import OSLog
import UIKit
import WebRTC

private let gptLiveAudioLogger = Logger(subsystem: "com.milim.relay", category: "GPTLive")

/// The audio operations the link drives. A seam so interruption handling is
/// testable without a real audio session or WebRTC.
@MainActor
protocol GPTLiveAudioSessionControlling: AnyObject {
    /// Takes the conversation lease (applies the capture policy).
    func acquire() throws
    /// Re-applies the leased policy after the system changed the session.
    func reassert() throws
    func release()
    /// Lets WebRTC start its audio unit on the active session.
    func enableWebRTCAudio()
    /// Stops WebRTC's audio unit; the session is no longer usable.
    func disableWebRTCAudio()
}

@MainActor
final class GPTLiveAudioLink {
    /// The call's audio paused (`true`) or came back (`false`).
    var onPausedChanged: (@MainActor (Bool) -> Void)?
    /// Tries to resume after a failed one: the session can still be
    /// settling right after the other sound let go.
    static let resumeRetryDelays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2)]

    private let audio: GPTLiveAudioSessionControlling
    private let center: NotificationCenter
    private var observers: [NSObjectProtocol] = []
    private(set) var isRunning = false
    private(set) var isInterrupted = false
    /// WebRTC's audio waits for `releaseHold()`: a reconnect's session
    /// leaves the microphone to the capture keeping what the user says
    /// while the call is down (issue 3874) until it's ready.
    private(set) var isHeld = false
    private var resumeTask: Task<Void, Never>?

    init(audio: GPTLiveAudioSessionControlling, center: NotificationCenter = .default) {
        self.audio = audio
        self.center = center
    }

    deinit {
        observers.forEach(center.removeObserver)
        resumeTask?.cancel()
    }

    func start(held: Bool = false) throws {
        guard !isRunning else { return }
        try audio.acquire()
        isRunning = true
        isInterrupted = false
        isHeld = held
        enableWebRTCAudio()
        // Session notifications can arrive on any thread.
        observers = [
            center.addObserver(forName: .audioSessionInterruption, object: nil, queue: nil) { [weak self] note in
                let interruption = AudioSessionInterruption(note)
                Task { @MainActor [weak self] in
                    switch interruption {
                    case .began?: self?.interruptionBegan()
                    case .ended?: self?.interruptionEnded()
                    case nil: break
                    }
                }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] note in
                let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                Task { @MainActor [weak self] in self?.routeChanged(reason) }
            },
            // Not every interruption gets an end (Apple doesn't promise
            // one): coming back to the app is another chance to resume.
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in self?.appBecameActive() }
            },
            // In a call from Hermes, CallKit owns the session: it takes the
            // audio away and gives it back, often with no interruption end,
            // and off screen no app activation follows either (#1145).
            center.addObserver(forName: .hermesCallAudioDeactivated, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in self?.interruptionBegan() }
            },
            center.addObserver(forName: .hermesCallAudioActivated, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in self?.callAudioActivated() }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in self?.mediaServicesWereReset() }
            },
        ]
    }

    func stop() {
        observers.forEach(center.removeObserver)
        observers = []
        resumeTask?.cancel()
        resumeTask = nil
        guard isRunning else { return }
        isRunning = false
        isInterrupted = false
        isHeld = false
        audio.disableWebRTCAudio()
        audio.release()
    }

    /// Lets WebRTC's audio start, unless the call is paused (its resume
    /// starts it then).
    func releaseHold() {
        guard isHeld else { return }
        isHeld = false
        guard isRunning, !isInterrupted else { return }
        audio.enableWebRTCAudio()
    }

    private func enableWebRTCAudio() {
        guard !isHeld else { return }
        audio.enableWebRTCAudio()
    }

    func interruptionBegan() {
        guard isRunning, !isInterrupted else { return }
        gptLiveAudioLogger.notice("GPT-Live audio interrupted")
        pause()
    }

    /// Media services reset invalidates the audio session and WebRTC's audio
    /// unit: pause cleanly and retry reasserting once mediaserverd recovers.
    func mediaServicesWereReset() {
        guard isRunning else { return }
        gptLiveAudioLogger.notice("GPT-Live audio media services were reset; pausing and scheduling recovery")
        if isInterrupted {
            audio.disableWebRTCAudio()
        } else {
            pause()
        }
        scheduleResume(after: Self.resumeRetryDelays)
    }

    /// Resumes whether or not the system says it should: the call is still
    /// live, and a conversation that silently stays mute is worse than one
    /// that tries. A resume that fails is tried again shortly, and the call
    /// stays paused (never lost) until one works.
    func interruptionEnded() {
        guard isRunning, isInterrupted else { return }
        if !resume() { scheduleResume(after: Self.resumeRetryDelays) }
    }

    func appBecameActive() {
        guard isRunning, isInterrupted else { return }
        if !resume() { scheduleResume(after: Self.resumeRetryDelays) }
    }

    /// CallKit activated a call's audio. Paused, the call resumes. Running,
    /// the call started before CallKit's audio was on (answered in the car,
    /// it can come after the call's wait for it): WebRTC's audio restarts
    /// on the session CallKit activated, as Apple has CallKit apps start
    /// their audio in `didActivate`.
    func callAudioActivated() {
        guard isRunning else { return }
        if isInterrupted {
            if !resume() { scheduleResume(after: Self.resumeRetryDelays) }
            return
        }
        // The call's policy on CallKit's session first, as a resume does.
        do {
            try audio.reassert()
        } catch {
            gptLiveAudioLogger.error("GPT-Live audio couldn't reapply on the call's audio: \(LogRedaction.describing(error), privacy: .public)")
            pause()
            scheduleResume(after: Self.resumeRetryDelays)
            return
        }
        audio.disableWebRTCAudio()
        enableWebRTCAudio()
        HermesCallTrace.shared.note("GPT-Live audio restarted on the call's audio")
    }

    /// The system may have torn the session down with the old route (a
    /// Bluetooth headset dropping) even when its category looks unchanged,
    /// so every route change reasserts the lease, as the classic capture
    /// service does; the coordinator makes a redundant one cheap. A policy
    /// that can't be reapplied means another sound holds the session (an
    /// alarm's route change can arrive before its interruption): the call
    /// pauses instead of ending (#376).
    func routeChanged(_ reason: AVAudioSession.RouteChangeReason?) {
        // Our own policy changes post category changes: never loop on them.
        guard isRunning, reason != .categoryChange else { return }
        // Paused: a route change is another chance to get the audio back.
        if isInterrupted {
            if !resume() { scheduleResume(after: Self.resumeRetryDelays) }
            return
        }
        do {
            try audio.reassert()
        } catch {
            gptLiveAudioLogger.error("GPT-Live audio couldn't reapply after a route change: \(LogRedaction.describing(error), privacy: .public)")
            pause()
            scheduleResume(after: Self.resumeRetryDelays)
        }
    }

    private func pause() {
        isInterrupted = true
        audio.disableWebRTCAudio()
        // A call from Hermes paused off screen was silent with no sign
        // why (#1145): its trace says so.
        HermesCallTrace.shared.note("GPT-Live audio paused")
        onPausedChanged?(true)
    }

    /// True once the audio is back (or there is nothing to resume).
    @discardableResult
    private func resume() -> Bool {
        guard isRunning, isInterrupted else { return true }
        do {
            try audio.reassert()
        } catch {
            gptLiveAudioLogger.notice("GPT-Live audio not back yet: \(LogRedaction.describing(error), privacy: .public)")
            return false
        }
        resumeTask?.cancel()
        resumeTask = nil
        isInterrupted = false
        enableWebRTCAudio()
        HermesCallTrace.shared.note("GPT-Live audio back")
        onPausedChanged?(false)
        return true
    }

    private func scheduleResume(after delays: [Duration]) {
        resumeTask?.cancel()
        resumeTask = Task { [weak self] in
            for delay in delays {
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled, self.isRunning, self.isInterrupted else { return }
                if self.resume() { return }
            }
        }
    }
}

/// The real session: the shared coordinator's lease plus RTCAudioSession.
@MainActor
final class SystemGPTLiveAudioSession: GPTLiveAudioSessionControlling {
    private let coordinator: VoiceAudioSessionCoordinator
    private var lease: VoiceAudioLease?

    init(coordinator: VoiceAudioSessionCoordinator? = nil) {
        self.coordinator = coordinator ?? .shared
    }

    func acquire() throws {
        // Before the switch below is set, so that its own stop stays paired.
        coordinator.onGuestCallMustYield?()
        // In a call from Hermes, the call's policy: WebRTC applies this one
        // itself, and `.defaultToSpeaker` there would take the speaker off
        // the call screen's Speaker button (see `nativeCall`).
        let configuration = coordinator.isInNativeCall
            ? VoiceAudioSessionConfiguration.nativeCall
            : VoiceAudioSessionConfiguration.capture
        let webRTC = RTCAudioSessionConfiguration.webRTC()
        webRTC.category = configuration.category.rawValue
        webRTC.mode = configuration.mode.rawValue
        webRTC.categoryOptions = configuration.options
        RTCAudioSessionConfiguration.setWebRTC(webRTC)
        let session = RTCAudioSession.sharedInstance()
        session.useManualAudio = true
        session.isAudioEnabled = false
        lease = try coordinator.acquire(.conversationCapture)
    }

    func reassert() throws {
        try coordinator.reassert()
    }

    func release() {
        guard let lease else { return }
        self.lease = nil
        coordinator.release(lease)
    }

    func enableWebRTCAudio() {
        let session = RTCAudioSession.sharedInstance()
        // Activation and deactivation are counted by WebRTC: keep them paired.
        guard !session.isAudioEnabled else { return }
        session.audioSessionDidActivate(AVAudioSession.sharedInstance())
        session.isAudioEnabled = true
    }

    func disableWebRTCAudio() {
        let session = RTCAudioSession.sharedInstance()
        guard session.isAudioEnabled else { return }
        session.isAudioEnabled = false
        session.audioSessionDidDeactivate(AVAudioSession.sharedInstance())
    }
}
