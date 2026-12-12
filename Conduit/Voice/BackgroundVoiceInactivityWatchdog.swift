//
//  BackgroundVoiceInactivityWatchdog.swift
//  Conduit
//
//  Ends a forgotten live voice call after prolonged silence while Conduit is in
//  the background with neither CarPlay nor a native CallKit call presenting it,
//  so an unattended locked phone never streams an open microphone or accrues
//  live API billing indefinitely.
//

import Foundation
import OSLog

private let backgroundVoiceWatchdogLogger = Logger(subsystem: "com.milim.relay", category: "VoiceLifecycle")

@MainActor
final class BackgroundVoiceInactivityWatchdog {
    /// Default silence window before auto-ending an unattended background call.
    static let defaultTimeout: Duration = .seconds(300)

    var timeout: Duration
    private let sleep: @MainActor (Duration) async throws -> Void
    private var isGuarded = false
    private var isSessionActive = false
    private var generation: UInt64 = 0
    private var task: Task<Void, Never>?
    private var onTimeout: (@MainActor () -> Void)?

    init(
        timeout: Duration = BackgroundVoiceInactivityWatchdog.defaultTimeout,
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.timeout = timeout
        self.sleep = sleep
    }

    deinit {
        task?.cancel()
    }

    var isArmed: Bool { task != nil }

    /// Reconciles the watchdog against whether the app is currently in an
    /// unpresented background state and whether the call is live.
    func update(
        guarded: Bool,
        sessionActive: Bool,
        onTimeout: @escaping @MainActor () -> Void
    ) {
        self.onTimeout = onTimeout
        let wasArmedState = isGuarded && isSessionActive
        isGuarded = guarded
        isSessionActive = sessionActive
        let shouldArm = isGuarded && isSessionActive
        if !shouldArm {
            cancel()
        } else if !wasArmedState {
            arm()
        }
    }

    /// Resets the countdown on speech, reply audio, or tool/delegation activity.
    func recordActivity() {
        guard isGuarded && isSessionActive else { return }
        arm()
    }

    func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
    }

    private func arm() {
        generation &+= 1
        let current = generation
        task?.cancel()
        let duration = timeout
        let sleep = self.sleep
        task = Task { @MainActor [weak self] in
            do {
                try await sleep(duration)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.generation == current,
                  self.isGuarded, self.isSessionActive else { return }
            self.task = nil
            backgroundVoiceWatchdogLogger.notice("Auto-ending unattended background live voice call after inactivity timeout")
            self.onTimeout?()
        }
    }
}
