//
//  ConfigProfileViews.swift
//  Conduit
//
//  Banner, review sheet, and settings section for provider Configuration
//  Profiles (ConfigProfile.swift).
//

import SwiftUI
import UIKit

/// Banner shown over the main screen when a provider Configuration Profile
/// re-applied enforced settings or detected discrepancies with defaults.
struct ConfigProfileBanner: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var sync: ConfigProfileSync
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @State private var reviewing = false

    var body: some View {
        let scope = appState.configProfileScope
        let items = (sync.activeScope == scope) ? sync.bannerDiscrepancies : []
        ZStack(alignment: .top) {
            Color.clear.frame(width: 0, height: 0).allowsHitTesting(false)
            if !items.isEmpty {
                bannerContent(items: items)
            }
        }
        .sheet(isPresented: $reviewing) {
            ConfigProfileReviewSheet(sync: sync)
                .environmentObject(appState)
                .foldAwareDetents([.medium, .large])
        }
    }

    private func bannerContent(items: [ConfigProfileDiscrepancy]) -> some View {
        let profileName = sync.state(for: appState.configProfileScope)?.lastProfile?.name
            ?? AppLocalization.string("Configuration profile", table: .settings)
        let enforcedCount = items.filter { $0.mode == .enforced }.count
        let message: String
        if enforcedCount > 0 {
            message = String(
                format: AppLocalization.string("%@ re-applied managed settings", table: .settings),
                profileName
            )
        } else {
            message = String(
                format: AppLocalization.string("%@ has setting differences", table: .settings),
                profileName
            )
        }

        return HStack(spacing: 10) {
            Image(systemName: "checkmark.seal")
                .foregroundStyle(Color.conduitAura)
                .accessibilityHidden(true)
            Text(verbatim: message)
                .scaledFont(.subheadline)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(AppLocalization.string("Review")) {
                reviewing = true
            }
            .scaledFont(.subheadline.weight(.semibold))
            .accessibilityIdentifier("configProfile.review")
            Button {
                if let scope = appState.configProfileScope {
                    sync.dismissBanner(scope: scope)
                }
            } label: {
                Image(systemName: "xmark")
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel(Text(AppLocalization.string("Close")))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .conduitGlassSurface(cornerRadius: 18, tint: .conduitAura.opacity(0.08))
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .transition(.move(edge: .top).combined(with: .opacity))
        .task(id: items.map(\.id)) {
            UIAccessibility.post(notification: .announcement, argument: message)
        }
    }
}

/// Sheet listing active Configuration Profile details and discrepancies.
struct ConfigProfileReviewSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var sync: ConfigProfileSync
    @ObservedObject var appLanguage = AppLanguageStore.shared

    var body: some View {
        let state = sync.state(for: appState.configProfileScope)
        let profile = state?.lastProfile
        let enforcedItems = (state?.discrepancies ?? []).filter { $0.mode == .enforced }
        let defaultItems = (state?.discrepancies ?? []).filter { $0.mode == .default }

        NavigationStack {
            List {
                if let profile {
                    Section {
                        LabeledContent(AppLocalization.string("Profile"), value: profile.name)
                        LabeledContent(AppLocalization.string("Version"), value: profile.version)
                        if let description = profile.metadata["description"], !description.isEmpty {
                            Text(verbatim: description)
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !enforcedItems.isEmpty {
                    Section(AppLocalization.string("Enforced settings re-applied", table: .settings)) {
                        ForEach(enforcedItems) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: item.title)
                                    .scaledFont(.subheadline.weight(.medium))
                                Text(verbatim: "\(item.actualDisplay) → \(item.expectedDisplay)")
                                    .scaledFont(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if !defaultItems.isEmpty {
                    Section(AppLocalization.string("Differences from defaults", table: .settings)) {
                        ForEach(defaultItems) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: item.title)
                                    .scaledFont(.subheadline.weight(.medium))
                                Text(verbatim: "\(item.actualDisplay) → \(item.expectedDisplay)")
                                    .scaledFont(.footnote)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 12) {
                                    Button(AppLocalization.string("Re-apply default", table: .settings)) {
                                        appState.reapplyConfigProfileDefaults([item.key])
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .accessibilityLabel(
                                        String(
                                            format: AppLocalization.string("Re-apply default, %@", table: .settings),
                                            item.title
                                        )
                                    )

                                    if item.action == .kept {
                                        Text(AppLocalization.string("Kept", table: .settings))
                                            .scaledFont(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                    } else {
                                        Button(AppLocalization.string("Keep mine", table: .settings)) {
                                            appState.keepConfigProfileDefaults([item.key])
                                            UIAccessibility.post(
                                                notification: .announcement,
                                                argument: String(
                                                    format: AppLocalization.string("Keep mine, %@", table: .settings),
                                                    item.title
                                                )
                                            )
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .accessibilityLabel(
                                            String(
                                                format: AppLocalization.string("Keep mine, %@", table: .settings),
                                                item.title
                                            )
                                        )
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle(AppLocalization.string("Configuration profile", table: .settings))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) {
                        if let scope = appState.configProfileScope {
                            sync.dismissBanner(scope: scope)
                        }
                        dismiss()
                    }
                }
            }
        }
    }
}

/// Compact section shown in Settings > Conduit plugin when a host supplies a
/// Configuration Profile.
struct ConfigProfileSettingsSection: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var sync: ConfigProfileSync
    @State private var showingReview = false

    var body: some View {
        let state = sync.state(for: appState.configProfileScope)
        if let profile = state?.lastProfile {
            ConduitSettingsSection(
                title: AppLocalization.string("Configuration profile", table: .settings),
                symbol: "checkmark.seal",
                tint: .conduitAura
            ) {
                SettingsMetricRow(
                    label: AppLocalization.string("Profile"),
                    value: profile.name,
                    lineLimit: 1
                )
                SettingsMetricRow(
                    label: AppLocalization.string("Version"),
                    value: profile.version,
                    lineLimit: 1
                )
                if let count = state?.discrepancies.filter({ $0.action != .kept }).count, count > 0 {
                    Button {
                        showingReview = true
                    } label: {
                        SettingsMetricRow(
                            label: AppLocalization.string("Setting differences", table: .settings),
                            value: "\(count)",
                            valueColor: .orange
                        )
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    Task { await appState.syncConfigProfile(force: true) }
                } label: {
                    HStack {
                        Text(AppLocalization.string("Check profile now", table: .settings))
                        Spacer()
                        if sync.isChecking {
                            ProgressView()
                        }
                    }
                }
                .disabled(sync.isChecking)
            }
            .sheet(isPresented: $showingReview) {
                ConfigProfileReviewSheet(sync: sync)
                    .environmentObject(appState)
                    .foldAwareDetents([.medium, .large])
            }
        }
    }
}
