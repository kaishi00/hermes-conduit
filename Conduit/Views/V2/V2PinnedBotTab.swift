//
//  V2PinnedBotTab.swift
//  Conduit
//
//  Root view for the optional Pinned Bot tab (`V2Tab.pinnedBot`): shows the
//  pinned bot's canonical Bot Chat directly (no Back button, no swipe-back),
//  or a clean empty state with a "Choose Bot" picker when the pinned bot
//  has been deleted or is unavailable.
//

import SwiftUI

struct V2PinnedBotTab: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var pinnedBotStore = PinnedBotStore.shared
    @Environment(\.v2Shell) private var shell
    @Environment(\.v2TabBarClearance) private var tabBarClearance
    @State private var showsBotPicker = false

    private var resolution: PinnedBotResolution {
        appState.resolvedPinnedBot(store: pinnedBotStore)
    }

    private var openTriggerID: String {
        guard shell.isTabActive else { return "inactive" }
        switch resolution {
        case .bot(let bot, let farDashboardID):
            return "bot|\(appState.activeDashboardID?.uuidString ?? "")|\(farDashboardID?.uuidString ?? "")|\(bot.name.lowercased())|\(appState.isConnected)"
        case .deleted(let name):
            return "deleted|\(appState.activeDashboardID?.uuidString ?? "")|\(name)"
        case .pending(let selection):
            return "pending|\(appState.activeDashboardID?.uuidString ?? "")|\(selection.dashboardID?.uuidString ?? "")|\(selection.profileName.lowercased())|\(appState.isConnected)"
        }
    }

    var body: some View {
        NavigationStack {
            content
                .windowSideContent()
        }
        .task(id: openTriggerID) {
            guard shell.isTabActive else { return }
            switch resolution {
            case .bot(let bot, let farDashboardID):
                guard !appState.isShowingPinnedBot(bot, dashboardID: farDashboardID) else { return }
                await appState.openPinnedBotChat(bot, dashboardID: farDashboardID)
            case .pending:
                if appState.isConnected, !appState.isOwnBotRosterLoadedForPinnedBot {
                    await appState.refreshBotRoster()
                }
            case .deleted:
                break
            }
        }
        .sheet(isPresented: $showsBotPicker) {
            V2PinnedBotPickerSheet()
                .environmentObject(appState)
        }
        .onChange(of: appState.activeDashboardID) { _, _ in
            showsBotPicker = false
        }
    }

    @ViewBuilder
    private var content: some View {
        switch resolution {
        case .bot:
            V2ConversationScreen(isPinnedBotRoot: true)
                .environment(\.v2ShownUpdates, nil)
        case .deleted(let name):
            deletedState(
                message: AppLocalization.string(
                    "\(name) is no longer available on this dashboard. Choose another bot to pin here.",
                    table: .bots
                )
            )
        case .pending:
            if appState.isOwnBotRosterLoadedForPinnedBot {
                deletedState(
                    message: AppLocalization.string(
                        "No bots are available on this dashboard yet.",
                        table: .bots
                    )
                )
            } else if case .failed(let message) = appState.botModePhase {
                ZStack {
                    V2Backdrop(drifts: false)
                    ContentUnavailableView {
                        Label(
                            AppLocalization.string("Could not load bots."),
                            systemImage: "exclamationmark.triangle"
                        )
                    } description: {
                        Text(verbatim: message)
                    } actions: {
                        Button(AppLocalization.string("Retry")) {
                            Task { await appState.refreshBotRoster() }
                        }
                    }
                    .padding(.bottom, tabBarClearance)
                }
                .navigationTitle(V2Tab.pinnedBot.title)
                .navigationBarTitleDisplayMode(.inline)
            } else {
                ZStack {
                    V2Backdrop(drifts: false)
                    ProgressView()
                }
                .padding(.bottom, tabBarClearance)
                .navigationTitle(V2Tab.pinnedBot.title)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    private func deletedState(message: String) -> some View {
        ZStack {
            V2Backdrop(drifts: false)
            VStack(spacing: 16) {
                V2TabGlyph(tab: .pinnedBot, size: 42, weight: .regular)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(AppLocalization.string("Pinned Bot Unavailable", table: .bots))
                    .scaledFont(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: message)
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                Button {
                    Haptics.selection()
                    showsBotPicker = true
                } label: {
                    Text(AppLocalization.string("Choose Bot"))
                        .scaledFont(.subheadline.weight(.semibold))
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.conduitAccent)
                .conduitGlassControl(cornerRadius: 22, tint: .conduitAccent.opacity(0.12))
                .accessibilityIdentifier("pinnedBot.chooseBot")
            }
            .padding(24)
            .padding(.bottom, tabBarClearance)
        }
        .navigationTitle(V2Tab.pinnedBot.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Sheet for choosing which bot is pinned to the Pinned Bot tab on the active
/// dashboard (including bots from combined dashboards when active).
struct V2PinnedBotPickerSheet: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var pinnedBotStore = PinnedBotStore.shared
    @Environment(\.dismiss) private var dismiss

    private var ownBots: [BotProfile] {
        appState.shownBotRoster.filter { !$0.isHiddenByMeta }
    }

    private var combinedSections: [CombinedDashboardBotsSection] {
        appState.otherCombinedDashboardsBots
    }

    private var currentSelection: PinnedBotSelection? {
        pinnedBotStore.selection(for: appState.activeDashboardID)
    }

    var body: some View {
        NavigationStack {
            ConduitList {
                Section {
                    Button {
                        Haptics.selection()
                        pinnedBotStore.unpin(for: appState.activeDashboardID)
                        appState.refreshTabMarks()
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            V2TabGlyph(tab: .pinnedBot, size: 18, weight: .semibold)
                                .foregroundStyle(Color.conduitAccent)
                                .frame(width: 28, height: 28)
                                .accessibilityHidden(true)
                            Text(AppLocalization.string("Default"))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            if currentSelection == nil {
                                Image(systemName: "checkmark")
                                    .scaledFont(.footnote.weight(.semibold))
                                    .foregroundStyle(Color.conduitAccent)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(currentSelection == nil ? .isSelected : [])
                }

                if !ownBots.isEmpty {
                    Section {
                        ForEach(ownBots) { bot in
                            let selected = pinnedBotStore.isPinned(
                                profileName: bot.name,
                                botDashboardID: nil,
                                for: appState.activeDashboardID
                            )
                            Button {
                                Haptics.selection()
                                pinnedBotStore.pin(
                                    profileName: bot.name,
                                    botDashboardID: nil,
                                    for: appState.activeDashboardID
                                )
                                appState.refreshTabMarks()
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    BotMonogramView(bot: bot, size: 28)
                                        .accessibilityHidden(true)
                                    Text(verbatim: bot.displayLabel)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    if selected {
                                        Image(systemName: "checkmark")
                                            .scaledFont(.footnote.weight(.semibold))
                                            .foregroundStyle(Color.conduitAccent)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }

                ForEach(combinedSections, id: \.dashboardID) { section in
                    Section {
                        ForEach(section.bots) { bot in
                            let selected = pinnedBotStore.isPinned(
                                profileName: bot.name,
                                botDashboardID: section.dashboardID,
                                for: appState.activeDashboardID
                            )
                            let avatarURL = AppState.avatar(in: section.avatars, for: bot.name)
                            Button {
                                Haptics.selection()
                                pinnedBotStore.pin(
                                    profileName: bot.name,
                                    botDashboardID: section.dashboardID,
                                    for: appState.activeDashboardID
                                )
                                appState.refreshTabMarks()
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    BotAvatarView(
                                        name: bot.name,
                                        label: bot.displayLabel,
                                        colorString: bot.shownColor,
                                        image: avatarURL.flatMap { ProfileAvatarImageCache.image(at: $0) },
                                        size: 28,
                                        face: bot.faceLook
                                    )
                                    .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: bot.displayLabel)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        HStack(spacing: 4) {
                                            CombinedDashboardBadge.Mark(badge: section.badge, size: 14)
                                            Text(verbatim: section.badge.name)
                                                .scaledFont(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    if selected {
                                        Image(systemName: "checkmark")
                                            .scaledFont(.footnote.weight(.semibold))
                                            .foregroundStyle(Color.conduitAccent)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    } header: {
                        Text(verbatim: section.badge.name)
                    }
                }
            }
            .navigationTitle(AppLocalization.string("Choose Bot"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                }
            }
        }
        .foldAwareDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
