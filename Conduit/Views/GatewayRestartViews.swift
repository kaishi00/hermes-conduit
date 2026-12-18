//
//  GatewayRestartViews.swift
//  Conduit
//
//  Restart Gateway's confirmation and progress, shared by the chat's Gateway
//  sheet and Settings > Connection (AppState+GatewayRestart.swift).
//

import SwiftUI

extension View {
    /// Asks before Restart Gateway runs: the gateway serves every messaging
    /// channel, and a shared one every profile on the host.
    func gatewayRestartConfirmation(isPresented: Binding<Bool>) -> some View {
        modifier(GatewayRestartConfirmation(isPresented: isPresented))
    }
}

private struct GatewayRestartConfirmation: ViewModifier {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.confirmationDialog("Restart the gateway?", isPresented: $isPresented, titleVisibility: .visible) {
            Button("Restart Gateway", role: .destructive) { appState.restartGateway() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hermes restarts its gateway process. Messaging channels, running sessions and any profiles that share this gateway reconnect once it's back.")
        }
    }
}

/// Where Restart Gateway stands: what Hermes is doing while the gateway
/// comes back, then how it went. Shows nothing until a restart starts.
struct GatewayRestartStatusView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Group {
            if let row = Self.row(for: appState.activeGatewayRestart) {
                VStack(alignment: .leading, spacing: 4) {
                    rowView(row)
                    if case .restarting(.draining, _) = appState.activeGatewayRestart {
                        GatewayWaitView().padding(.leading, 28)
                    }
                }
                // The first step: the change from idle lands before this
                // row exists to see it.
                .onAppear {
                    guard appState.activeGatewayRestart.isInProgress else { return }
                    AccessibilityNotification.Announcement(row.title).post()
                }
            }
        }
        // VoiceOver hears each step and the outcome as they land, once per
        // step: a new log line under the same step isn't announced. Held
        // by the row, so only once it shows.
        .onChange(of: appState.activeGatewayRestart) { previous, state in
            guard let row = Self.row(for: state), row.title != Self.row(for: previous)?.title else { return }
            AccessibilityNotification.Announcement(row.title).post()
        }
    }

    private struct GatewayRestartRow {
        var title: String
        var detail: String?
        /// The detail is Hermes' own words, shown verbatim.
        var logDetail = false
        /// Nil while the restart is still going: a spinner shows instead,
        /// and there's nothing to dismiss.
        var symbol: String?
        var tint: Color = .secondary
    }

    private static func row(for state: GatewayRestartState) -> GatewayRestartRow? {
        switch state {
        case .idle:
            return nil
        case .requesting:
            return GatewayRestartRow(title: AppLocalization.string("Asking Hermes to restart the gateway…", table: .connection))
        case .restarting(let stage, let detail):
            return GatewayRestartRow(title: title(for: stage), detail: detail, logDetail: true)
        case .restarted(let sharedProfiles):
            return GatewayRestartRow(
                title: AppLocalization.string("Gateway restarted", table: .connection),
                detail: sharedProfiles.isEmpty ? nil : AppLocalization.string("Profiles on this gateway: \(list(sharedProfiles))", table: .connection),
                symbol: "checkmark.circle.fill",
                tint: .green
            )
        case .failed(let detail):
            return GatewayRestartRow(
                title: AppLocalization.string("Couldn't restart the gateway", table: .connection),
                detail: detail,
                logDetail: true,
                symbol: "exclamationmark.triangle.fill",
                tint: .red
            )
        case .failedToStart:
            return GatewayRestartRow(
                title: AppLocalization.string("The gateway didn't start", table: .connection),
                detail: AppLocalization.string("Run hermes gateway status on the host to see why.", table: .connection),
                symbol: "exclamationmark.triangle.fill",
                tint: .red
            )
        case .notBackYet:
            return GatewayRestartRow(
                title: AppLocalization.string("The gateway isn't back yet", table: .connection),
                detail: AppLocalization.string("It may still be finishing running tasks. Run hermes gateway status on the host to check.", table: .connection),
                symbol: "clock.badge.exclamationmark",
                tint: .orange
            )
        case .unsupported:
            return GatewayRestartRow(
                title: AppLocalization.string("This Hermes can't restart its gateway from Conduit", table: .connection),
                detail: AppLocalization.string("Update Hermes, or run hermes gateway restart on the host.", table: .connection),
                symbol: "exclamationmark.circle.fill",
                tint: .orange
            )
        }
    }

    private func rowView(_ row: GatewayRestartRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            // The icon and text read as one VoiceOver element; the dismiss
            // button beside them stays its own.
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if let symbol = row.symbol {
                    Image(systemName: symbol).foregroundStyle(row.tint).accessibilityHidden(true)
                } else {
                    ProgressView().controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: row.title)
                        .scaledFont(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = row.detail, !detail.isEmpty {
                        // A log line is at most 240 characters, so it wraps
                        // in full at any text size.
                        Text(verbatim: detail)
                            .scaledFont(row.logDetail ? .caption.monospaced() : .footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if row.symbol != nil {
                Button { appState.dismissGatewayRestartOutcome() } label: {
                    Image(systemName: "xmark")
                        .scaledFont(.footnote.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Dismiss")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func title(for stage: GatewayRestartStage) -> String {
        switch stage {
        case .draining: return AppLocalization.string("Letting running tasks finish…")
        case .stopping: return AppLocalization.string("Stopping the gateway…", table: .connection)
        case .starting: return AppLocalization.string("Starting the gateway…", table: .connection)
        }
    }

    private static func list(_ names: [String]) -> String {
        names.formatted(.list(type: .and, width: .narrow).locale(AppLocalization.formattingLocale))
    }
}

/// Under "Letting running tasks finish…" (Restart Gateway and the plugin
/// update alike): what the restart waits on, when it goes ahead anyway, and
/// Restart now. Reads the plugin every few seconds while it shows; with an
/// older plugin it shows nothing. `dashboard`: another combined dashboard's
/// (its row on Settings > Conduit plugin), read and restarted through its
/// kept connection; nil is the one on screen.
struct GatewayWaitView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    var dashboard: UUID? = nil
    @State private var work: GatewayWork?

    static let pollInterval: Duration = .seconds(5)

    /// Managed hosts own the plugin/gateway lifecycle; hide the force-restart
    /// CTA unless a plugin update restart is already waiting on the host.
    static func showsRestartNow(plugin: NotifierPluginStatus) -> Bool {
        !(plugin.isManaged && !plugin.restartPending)
    }

    private var shownDashboard: UUID? { dashboard ?? appState.activeDashboardID }
    private var restartingNow: Bool { appState.gatewayRestartingNowDashboards.contains(shownDashboard) }

    var body: some View {
        Group {
            if appState.namesGatewayWork(onDashboard: dashboard) {
                VStack(alignment: .leading, spacing: 6) {
                    if let work {
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(work.lines(now: context.date).enumerated()), id: \.offset) { _, line in
                                    Text(verbatim: line)
                                        .scaledFont(.footnote)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if let restartsBy = work.restartsBy {
                                    Text(verbatim: AppLocalization.string("Restarts on its own by \(restartsBy.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(AppLocalization.formattingLocale)))", table: .connection))
                                        .scaledFont(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    if let failure = appState.gatewayRestartNowFailure,
                       failure.shows(on: shownDashboard) {
                        Text(verbatim: failure.message)
                            .scaledFont(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if Self.showsRestartNow(plugin: dashboard.map { appState.otherDashboardPluginStatus($0) } ?? appState.notifierPlugin) {
                        Button {
                            Task { await appState.restartGatewayNow(onDashboard: dashboard) }
                        } label: {
                            Text(verbatim: restartingNow ? AppLocalization.string("Stopping running tasks…", table: .connection) : AppLocalization.string("Restart Now", table: .connection))
                                .scaledFont(.subheadline.weight(.semibold))
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .disabled(restartingNow)
                        .accessibilityHint(Text(AppLocalization.string("Stops the running tasks and restarts the gateway now.", table: .connection)))
                        .accessibilityIdentifier("gatewayRestart.restartNow")
                    }
                }
                // VoiceOver hears a failed Restart now: nothing else on the
                // screen changes when it fails.
                .onChange(of: appState.gatewayRestartNowFailure) { _, failure in
                    guard let failure, failure.shows(on: shownDashboard) else { return }
                    AccessibilityNotification.Announcement(failure.message).post()
                }
                .task {
                    while !Task.isCancelled {
                        if let latest = await appState.gatewayWork(onDashboard: dashboard) { work = latest }
                        try? await Task.sleep(for: Self.pollInterval)
                    }
                }
            }
        }
    }
}
