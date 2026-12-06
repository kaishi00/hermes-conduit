import SwiftUI

/// Settings > Calls from Hermes' Test a call (plugin 0.239+, `call-test`):
/// Try a test call rings the device the profile's calls go to at once and
/// says where it went or where it stopped, and the devices the profile
/// notifies are listed under it, each with Ring calls here, so which device
/// rings is seen and changed where calls are set up (Eric, 2026-12-06).
struct HermesTestCallSection: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var notifications = PushNotificationService.shared
    let profile: String
    @State private var ringing = false
    @State private var result: HermesTestCallResult?
    @State private var failure: HermesTestCallFailure?
    /// Bumped after each ring: a refused pairing may have moved.
    @State private var devicesRefresh = 0

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Test a call", table: .voice), symbol: "phone.circle", tint: .conduitAccent) {
            VStack(alignment: .leading, spacing: 10) {
                if HermesTestCall.isDevelopmentBuild {
                    Label(AppLocalization.string("This is a development build of Conduit. Apple only rings TestFlight and App Store builds, so calls from Hermes can't ring this iPhone.", table: .voice),
                          systemImage: "hammer.fill")
                        .scaledFont(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("hermesCalls.developmentBuild")
                }
                Button {
                    Task { await ring() }
                } label: {
                    Label(ringing ? AppLocalization.string("Ringing…", table: .voice) : AppLocalization.string("Try a test call", table: .voice),
                          systemImage: "phone.fill")
                }
                .buttonStyle(.settings)
                .disabled(ringing)
                .accessibilityIdentifier("settings.hermesCallsTest")
                Text(AppLocalization.string("Rings the device calls go to right away, with no chat. Answer it to hear that calls work.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                if let result {
                    Label(result.message(thisInstallationID: notifications.installationID, developmentBuild: HermesTestCall.isDevelopmentBuild),
                          systemImage: result.rang ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .scaledFont(.footnote)
                        .foregroundStyle(result.rang ? .green : .orange)
                        .accessibilityIdentifier("settings.hermesCallsTestResult")
                } else if let failure {
                    Label(failure.message,
                          systemImage: "exclamationmark.triangle.fill")
                        .scaledFont(.footnote)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("settings.hermesCallsTestResult")
                }
                if appState.notifierPlugin.reports("pairing-devices") {
                    PairedDevicesList(profile: profile, refreshToken: devicesRefresh)
                        // Another dashboard's or profile's list starts empty.
                        .id(owner)
                }
            }
        }
        // Another profile's or dashboard's result isn't this one's (two
        // dashboards both have a "default").
        .onChange(of: owner) { _, _ in
            result = nil
            failure = nil
        }
    }

    /// The dashboard and profile this section speaks for.
    private var owner: String { "\(appState.activeDashboardID?.uuidString ?? "")|\(profile)" }

    private func ring() async {
        guard !ringing else { return }
        ringing = true
        result = nil
        failure = nil
        let asked = owner
        let answer = await appState.ringHermesTestCall(profile: profile)
        ringing = false
        guard asked == owner else { return }
        switch answer {
        case .success(let rang): result = rang
        case .failure(let why): failure = why
        }
        devicesRefresh += 1
    }
}
