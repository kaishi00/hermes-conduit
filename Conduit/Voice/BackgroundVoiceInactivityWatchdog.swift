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

    var timeout: Duration {
        didSet {
            guard isGuarded && isSessionActive, timeout != oldValue else { return }
            deadline = now().advanced(by: timeout)
            // Restart sleep so a shortened timeout wakes promptly instead of waiting out the old one.
            arm()
        }
    }
    private let now: @MainActor () -> ContinuousClock.Instant
    private let sleep: @MainActor (Duration) async throws -> Void
    private var isGuarded = false
    private var isSessionActive = false
    private var generation: UInt64 = 0
    private var deadline: ContinuousClock.Instant?
    private var task: Task<Void, Never>?
    private var onTimeout: (@MainActor () -> Void)?

    init(
        timeout: Duration = BackgroundVoiceInactivityWatchdog.defaultTimeout,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.timeout = timeout
        self.now = now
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
            deadline = now().advanced(by: timeout)
            arm()
        }
    }

    /// Extends the inactivity deadline on speech, reply audio, or tool/delegation
    /// activity without cancelling and recreating the sleeping task per chunk.
    func recordActivity() {
        guard isGuarded && isSessionActive else { return }
        deadline = now().advanced(by: timeout)
        if task == nil { arm() }
    }

    func cancel() {
        generation &+= 1
        deadline = nil
        task?.cancel()
        task = nil
    }

    private func arm() {
        generation &+= 1
        let current = generation
        task?.cancel()
        let sleep = self.sleep
        task = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.generation == current,
                  self.isGuarded, self.isSessionActive, let deadline = self.deadline {
                let remaining = self.now().duration(to: deadline)
                if remaining > .zero {
                    do {
                        try await sleep(remaining)
                    } catch {
                        return
                    }
                    continue
                }
                self.task = nil
                self.deadline = nil
                backgroundVoiceWatchdogLogger.notice("Auto-ending unattended background live voice call after inactivity timeout")
                self.onTimeout?()
                return
            }
        }
    }
}
