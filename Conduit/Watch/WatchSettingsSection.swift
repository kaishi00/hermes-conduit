//
//  WatchSettingsSection.swift
//  Conduit
//
//  Settings > CarPlay & Watch > Apple Watch: whether the Watch app is there, what a
//  Watch call may do on Hermes (jobs, approvals), GPT-Live's setup on the
//  Hermes host, and the call log to share for a support question.
//

import SwiftUI

@MainActor
struct WatchSettingsSection: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject private var link = WatchVoiceLink.shared
    @ObservedObject private var log = WatchPhoneCallLog.shared
    @StateObject private var gptLive = WatchGPTLiveSetup()
    @ObservedObject private var devices = WatchLocalLiveDeviceManager.shared
    @AppStorage(WatchLocalLiveDeviceManager.settingKey) private var deviceStartEnabled = true
    @AppStorage(WatchJobSettings.jobsPerCallKey) private var jobsPerCall = WatchJobSettings.defaultJobsPerCall
    @AppStorage(WatchJobSettings.voiceApprovalsKey) private var voiceApprovals = false
    @State private var confirmingClear = false

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Apple Watch", table: .watchCarPlay), symbol: "applewatch", tint: .conduitAura) {
            Label {
                Text(statusLine)
            } icon: {
                Image(systemName: link.isPaired ? "applewatch.radiowaves.left.and.right" : "applewatch.slash")
            }
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
            Text("Open Conduit on your Watch to talk to Hermes: the call starts right away, or with a tap if you turn off Call on open in the Watch's settings. Pick the voice on the Watch's home screen: Gemini Live and Qwen Live run on the Watch; GPT-Live, Grok and Local Live, your own speech server, run on your Hermes host. Calls keep going with your wrist down and your iPhone locked, and are saved to voice history.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)

            Stepper(value: $jobsPerCall, in: 0...WatchJobSettings.maximumJobsPerCall) {
                Text(jobsPerCall == 0
                    ? AppLocalization.string("Jobs per Watch call: through the iPhone", table: .watchCarPlay)
                    : AppLocalization.string("Jobs per Watch call: \(String(jobsPerCall))", table: .watchCarPlay))
            }
            .accessibilityIdentifier("voice.watchJobsPerCall")
            Text("Hermes jobs a Watch call can start, wrist up or down. Each runs as a normal Hermes chat under Voice Jobs, and Hermes' own approval settings apply.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            ConduitMenuPicker(
                value: voiceApprovals,
                choices: [
                    (id: false, title: AppLocalization.string("Tap")),
                    (id: true, title: AppLocalization.string("Tap or voice", table: .watchCarPlay)),
                ],
                onSelect: { voiceApprovals = $0 }
            ) {
                Text("Approve from the Watch").foregroundStyle(.secondary)
            }
            .disabled(jobsPerCall == 0)
            .accessibilityIdentifier("voice.watchApprovals")
            Text(voiceApprovals
                ? AppLocalization.string("A job's approval request shows on the Watch, and Gemini Live or Grok can also take your answer by voice. Voice only ever approves once. Text in a web page or a job's output could try to talk it into approving.", table: .watchCarPlay)
                : AppLocalization.string("A job's approval request shows on the Watch with Approve once and Deny.", table: .watchCarPlay))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)

            gptLiveRow

            deviceRow

            VStack(alignment: .leading, spacing: 6) {
                Text("Call log")
                    .scaledFont(.subheadline.weight(.semibold))
                Text("Timings and connection events from Watch calls, without what was said. Share it when reporting a problem.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    ShareLink(item: log.fileURL) {
                        Label("Share call log", systemImage: "square.and.arrow.up")
                    }
                    Spacer()
                    Button(role: .destructive) {
                        confirmingClear = true
                    } label: {
                        Text("Clear Log")
                    }
                    .confirmationDialog(AppLocalization.string("Clear the Watch call log?", table: .watchCarPlay), isPresented: $confirmingClear, titleVisibility: .visible) {
                        Button(AppLocalization.string("Clear Log"), role: .destructive) { log.clear() }
                    }
                }
                .scaledFont(.subheadline)
            }
        }
    }

    /// Local Live calls the Watch starts on its own, without waiting for
    /// this iPhone to wake.
    private var deviceRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(
                get: { deviceStartEnabled },
                set: { on in
                    deviceStartEnabled = on
                    let appState = AppStateRuntimeRegistry.shared.appState
                    Task { on ? await devices.enable(appState: appState) : await devices.disable(appState: appState) }
                }
            )) {
                Text("Start Local Live from the Watch").scaledFont(.subheadline.weight(.semibold))
            }
            .accessibilityIdentifier("watch.localLiveDeviceStart")
            Text("Your Hermes host answers Local Live calls from the Watch directly, so a call opens in seconds even with the iPhone asleep or in your bag. The Watch keeps calling your iPhone for the other voices.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if deviceStartEnabled {
                HStack(spacing: 6) {
                    Image(systemName: devices.stored?.usable() == true ? "checkmark.circle.fill" : "circle.dashed")
                        .foregroundStyle(devices.stored?.usable() == true ? Color.conduitAura : Color.secondary)
                    Text(devices.stored?.usable() == true
                        ? AppLocalization.string("Your Watch is registered — calls start on their own.", table: .watchCarPlay)
                        : (devices.registrationInFlight
                            ? AppLocalization.string("Registering your Watch…", table: .watchCarPlay)
                            : (devices.lastFailure ?? AppLocalization.string("Waiting for Hermes to register your Watch.", table: .watchCarPlay))))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var gptLiveRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("GPT-Live on the Watch")
                .scaledFont(.subheadline.weight(.semibold))
            Text("Your Hermes host holds GPT-Live's call for the Watch, with a small runtime it sets up once. The first call sets it up too, but that can take a few minutes.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                gptLiveStatus
                Spacer()
                if gptLive.canPrepare {
                    Button(AppLocalization.string("Set up")) { gptLive.prepare() }
                        .buttonStyle(.settings)
                        .accessibilityIdentifier("voice.watchGPTLiveSetup")
                }
            }
            .scaledFont(.caption)
        }
        .task { await gptLive.refresh() }
    }

    @ViewBuilder
    private var gptLiveStatus: some View {
        switch gptLive.state {
        case .unknown:
            Text("Checking…").foregroundStyle(.secondary)
        case .ready:
            Label(AppLocalization.string("Ready"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .preparing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Setting up on Hermes…").foregroundStyle(.secondary)
            }
        case .notSetUp:
            Text("Not set up yet").foregroundStyle(.secondary)
        case .failed(let reason):
            Text(reason).foregroundStyle(.orange)
        case .unavailable(let reason):
            Text(reason).foregroundStyle(.secondary)
        }
    }

    // `isWatchAppInstalled` has read false at launch with the Watch app
    // installed, so reachability comes first.
    private var statusLine: String {
        guard link.isActivated else { return AppLocalization.string("Checking for an Apple Watch…", table: .watchCarPlay) }
        guard link.isPaired else { return AppLocalization.string("No Apple Watch is paired with this iPhone.", table: .watchCarPlay) }
        if link.isReachable || link.isWatchAppInstalled { return AppLocalization.string("Conduit is on your Apple Watch.", table: .watchCarPlay) }
        return AppLocalization.string("Install Conduit on your Apple Watch from the Watch app on this iPhone.", table: .watchCarPlay)
    }
}

/// GPT-Live's WebRTC runtime on the Hermes host (watch-audio/status and
/// /prepare): whether a Watch call to GPT-Live can start at once.
@MainActor
final class WatchGPTLiveSetup: ObservableObject {
    enum State: Equatable {
        case unknown
        case ready
        case preparing
        case notSetUp
        case failed(String)
        case unavailable(String)
    }

    /// How often a setup in progress is checked while the screen is up.
    static let pollInterval: Duration = .seconds(3)
    /// Checks give up after this many; the next visit checks again.
    static let maxPolls = 120

    @Published private(set) var state: State = .unknown
    private let client = WatchToolGrantClient.activeDashboard()
    private var polling: Task<Void, Never>?

    var canPrepare: Bool {
        switch state {
        case .notSetUp, .failed: return true
        default: return false
        }
    }

    func refresh() async {
        let appState = AppStateRuntimeRegistry.shared.appState
        guard appState.isConnected else {
            state = .unavailable(AppLocalization.string("Connect to Hermes to check."))
            return
        }
        do {
            // The profile the Watch's calls run on (#1564).
            apply(try await client.audioStatus(profile: appState.handsFreeProfile))
        } catch {
            // A profile that turned the plugin off says how to turn it on.
            state = .unavailable(DashboardTicketBridgeError.pluginOffDetail(of: error)
                ?? PluginUpdateAsk.text(AppLocalization.string("Your Hermes host doesn't offer GPT-Live for the Watch. Update the Conduit notifier plugin.", table: .watchCarPlay)))
        }
    }

    func prepare() {
        let profile = AppStateRuntimeRegistry.shared.appState.handsFreeProfile
        state = .preparing
        polling?.cancel()
        let client = self.client
        // Holds the setup only weakly: leaving the screen stops the checks.
        polling = Task { [weak self] in
            do {
                let first = try await client.prepareAudio(profile: profile)
                self?.apply(first)
            } catch {
                self?.state = .failed(UserFacingError.message(for: error))
                return
            }
            for _ in 0..<Self.maxPolls {
                guard self?.state == .preparing, !Task.isCancelled else { return }
                do { try await Task.sleep(for: Self.pollInterval) } catch { return }
                guard let status = try? await client.audioStatus(profile: profile) else { continue }
                self?.apply(status)
            }
        }
    }

    private func apply(_ runtime: WatchToolGrantClient.AudioRuntime) {
        switch runtime.runtime {
        case "ready": state = .ready
        case "preparing": state = .preparing
        case "failed": state = .failed(runtime.reason ?? AppLocalization.string("Hermes couldn't set up GPT-Live for the Watch.", table: .watchCarPlay))
        default: state = .notSetUp
        }
    }
}
