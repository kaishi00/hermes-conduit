//
//  HermesFocusFilter.swift
//  Conduit
//
//  A Focus filter: in Settings > Focus > (a Focus) > Focus Filters, the user
//  adds Conduit and says what Hermes should know while that Focus is on (a
//  name such as "Work") and whether Hermes should hold its calls. iOS runs
//  this as the Focus turns on, and again with the default values as it turns
//  off, but only while Conduit runs: each sync pass reads `current` too, so
//  an end missed meanwhile goes with the next one. Conduit keeps the latest
//  state and, when the user shares Focus with Hermes, sends it with the next
//  upload. iOS's own Focus status API only
//  says "focused or not" and needs a communication-app entitlement, so a
//  filter is both more useful and asks for nothing.
//

import AppIntents
import Foundation

struct HermesFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Tell Hermes"
    static let description: IntentDescription? = IntentDescription(
        "Let your Hermes agent know which Focus you're in, and hold its calls while it's on.")

    @Parameter(title: "Name for Hermes", default: "")
    var label: String

    @Parameter(title: "Hold calls from Hermes", default: false)
    var holdCalls: Bool

    var displayRepresentation: DisplayRepresentation {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let held: LocalizedStringResource = "Hold Hermes calls"
        if name.isEmpty {
            let title: LocalizedStringResource = holdCalls ? held : "Tell Hermes"
            return DisplayRepresentation(title: title)
        }
        let subtitle: LocalizedStringResource? = holdCalls ? held : nil
        return DisplayRepresentation(title: "\(name)", subtitle: subtitle)
    }

    func perform() async throws -> some IntentResult {
        snapshot(at: Date()).save()
        await Self.share()
        return .result()
    }

    /// What this filter's values say. Turning off runs `perform` with the
    /// defaults, and `current` gives them with no Focus on: nothing named,
    /// nothing held.
    func snapshot(at date: Date) -> PhoneFocusSnapshot {
        let name = String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        return PhoneFocusSnapshot(active: !name.isEmpty || holdCalls, label: name.isEmpty ? nil : name,
                                  holdCalls: holdCalls, at: date)
    }

    /// The Focus as iOS has it now. iOS runs `perform` in the app only while
    /// it runs, so a Focus that ends while Conduit isn't running never says
    /// so (issue 4594): each phone sync pass, and each background wake for
    /// location, reads this instead. Nil when iOS can't say.
    static func currentReading() async -> PhoneFocusSnapshot? {
        guard let filter = try? await current else { return nil }
        return filter.snapshot(at: Date())
    }

    /// Focus filters run under a tight iOS background budget; cap the
    /// immediate upload so a slow or offline host never hangs the Focus
    /// transition. The saved snapshot still goes on the next sync.
    static let shareTimeout: TimeInterval = 6

    /// Sends the new state now when the user shares Focus with Hermes,
    /// capped to `shareTimeout` seconds.
    @MainActor
    private static func share() async {
        let app = AppStateRuntimeRegistry.shared.appState
        guard app.phoneSync.preferences.isOn, app.phoneSync.preferences.focus else { return }
        await bounded(timeout: shareTimeout) {
            _ = await app.runPhoneSync(reason: .focusChanged)
        }
    }

    @MainActor
    private final class BoundedRun {
        var finished = false
        var continuation: CheckedContinuation<Void, Never>?
        var workTask: Task<Void, Never>?
        var timerTask: Task<Void, Never>?

        func complete() {
            guard !finished else { return }
            finished = true
            timerTask?.cancel()
            timerTask = nil
            let pending = continuation
            continuation = nil
            pending?.resume()
        }

        func cancel() {
            workTask?.cancel()
            complete()
        }
    }

    /// Runs `work` up to `timeout` seconds, returning promptly when `timeout`
    /// elapses (even if `work` ignores cancellation) and cancelling `work`
    /// on timeout or parent cancellation.
    @MainActor
    static func bounded(timeout: TimeInterval, work: @escaping @MainActor () async -> Void) async {
        guard timeout > 0 else { return }
        let run = BoundedRun()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    run.finished = true
                    cont.resume()
                    return
                }
                run.continuation = cont
                run.workTask = Task { @MainActor in
                    await work()
                    run.complete()
                }
                run.timerTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(timeout))
                    guard !Task.isCancelled else { return }
                    run.cancel()
                }
            }
        } onCancel: {
            Task { @MainActor in
                run.cancel()
            }
        }
    }
}
