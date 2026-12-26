//
//  CapabilityUpdateViews.swift
//  Conduit
//
//  Check for Updates on Skills & tools, for every tab: the hub skills and
//  the plugins with a newer version, asked for together. Hermes updates its
//  hub skills in one run, so they are one group with one button; plugins
//  are picked one by one. Each half, and each plugin, says how it went by
//  itself. Hermes and the Conduit plugin update on their own pages.
//

import SwiftUI

struct CapabilityUpdateSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let store: CapabilitiesStore
    let refreshSkills: () async -> Void

    /// The plugins taken out of the selection: all start in it.
    @State private var unpicked: Set<String> = []
    @State private var approving: PluginUpdateItem?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    hubSection
                    pluginSection
                    // Once nothing is on its way: a restart would cut it off.
                    if store.pluginsNeedRestart, !store.updatesRunning, store.pluginUpdateRuns.values.contains(.updated) {
                        PluginRestartCard { store.pluginsNeedRestart = false }
                    }
                    if canTryAgain {
                        Button(AppLocalization.string("Try Again")) { Task { await store.checkForUpdates(onlyUnanswered: true) } }
                            .buttonStyle(.settingsPrimary)
                    }
                    Text(AppLocalization.string("Hermes and the Conduit plugin update on their own pages in Settings.", table: .bots))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }
                .padding(16)
                .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: store.hubSkillUpdates)
                .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: store.pluginCheck)
                .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: store.pluginUpdateRuns)
            }
            .background { SettingsBackdrop() }
            .navigationTitle(AppLocalization.string("Check for Updates"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
            .alert(
                Text("\(approving?.name ?? "") asks for more"),
                isPresented: Binding(get: { approving != nil }, set: { if !$0 { approving = nil } }),
                presenting: approving
            ) { item in
                Button(AppLocalization.string("Apply Update", table: .bots)) {
                    let pressed = store.generation
                    Task { await store.approvePluginUpdate(item, generation: pressed) }
                }
                Button(AppLocalization.string("Cancel"), role: .cancel) {}
            } message: { item in
                Text(verbatim: approvalText(item))
            }
        }
    }

    private var canTryAgain: Bool {
        store.updateCheckFailed && !store.checkingForUpdates && !store.updatesRunning
    }

    // MARK: Hub skills

    private var hubSection: some View {
        CapabilitySection(
            title: AppLocalization.string("Hub skills", table: .bots),
            symbol: "bag",
            tint: .conduitAura,
            footer: hubUpdates.isEmpty ? nil : AppLocalization.string("Hub skills update together: Hermes updates every hub skill with a newer version.", table: .bots)
        ) {
            VStack(alignment: .leading, spacing: 10) {
                if store.skillsUpdate == .running {
                    working(AppLocalization.string("Updating…"))
                } else {
                    if case .failed(let reason) = store.skillsUpdate {
                        problem(AppLocalization.string("Updating hub skills failed: \(reason)", table: .bots))
                    }
                    hubAnswer
                }
            }
            .padding(.vertical, 12)
        }
    }

    /// What Update All Hub Skills updates.
    private var hubUpdates: [HubSkillUpdate] {
        guard case .found(let rows) = store.hubSkillUpdates else { return [] }
        return rows.filter { !$0.needsHermesReview }
    }

    @ViewBuilder
    private var hubAnswer: some View {
        switch store.hubSkillUpdates {
        case .checking:
            working(AppLocalization.string("Checking the hub for updates…", table: .bots))
        case .failed(let reason):
            problem(AppLocalization.string("Couldn't check for updates: \(reason)", table: .bots))
        case .found(let rows):
            let updates = hubUpdates
            let reviewed = rows.filter(\.needsHermesReview)
            if !updates.isEmpty {
                Text(verbatim: names(updates.map(\.name)))
                    .scaledFont(.subheadline.weight(.semibold))
                if store.hubSkillsUpdateFinished {
                    note(AppLocalization.string("Hermes left these as they were. It keeps a skill you've edited on your host.", table: .bots))
                }
                Button {
                    updateHubSkills()
                } label: {
                    Label(AppLocalization.string("Update All Hub Skills", table: .bots), systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.settingsPrimary)
                .disabled(!appState.canChangeCapabilities)
                .accessibilityIdentifier("capabilities.updates.hub")
            } else if store.hubSkillsUpdateFinished {
                done(AppLocalization.string("Hermes finished updating your hub skills.", table: .bots))
            } else if reviewed.isEmpty, store.hubSkillCheckProblems.isEmpty {
                done(AppLocalization.string("Hub skills are up to date.", table: .bots))
            }
            if !reviewed.isEmpty {
                note(AppLocalization.string("Hermes asks you to review these in Hermes Desktop: \(names(reviewed.map(\.name)))", table: .bots))
            }
            ForEach(Array(store.hubSkillCheckProblems.enumerated()), id: \.offset) { _, reason in
                problem(AppLocalization.string("Couldn't check for updates: \(reason)", table: .bots))
            }
        case nil:
            EmptyView()
        }
    }

    private func updateHubSkills() {
        Haptics.selection()
        let pressed = store.generation
        Task {
            if await store.updateAllHubSkills(generation: pressed) { Haptics.success() }
            // Even a run that failed may have updated some of them. Another
            // bot's or dashboard's list has nothing to do with it.
            guard store.generation == pressed else { return }
            await refreshSkills()
        }
    }

    // MARK: Plugins

    private var pluginUpdates: [PluginUpdateItem] {
        guard case .found(let check) = store.pluginCheck else { return [] }
        return check.updates
    }

    /// The plugins Update Selected can still run: not yet, or it failed.
    private var pending: [PluginUpdateItem] {
        pluginUpdates.filter { store.pluginUpdateRuns[$0.id]?.canRun ?? true }
    }

    private var picked: [PluginUpdateItem] { pending.filter { !unpicked.contains($0.id) } }

    private var pluginSection: some View {
        CapabilitySection(title: AppLocalization.string("Plugins", table: .bots), symbol: "puzzlepiece.extension") {
            if pending.count > 1 {
                let all = picked.count == pending.count
                Button(all ? AppLocalization.string("Deselect All", table: .bots) : AppLocalization.string("Select All", table: .bots)) {
                    let ids = pending.map(\.id)
                    if all { unpicked.formUnion(ids) } else { unpicked.subtract(ids) }
                }
                .scaledFont(.subheadline)
                .frame(minHeight: 44)
                .disabled(store.pluginUpdatesRunning)
            }
        } content: {
            switch store.pluginCheck {
            case .checking:
                working(AppLocalization.string("Checking plugins for updates…", table: .bots)).padding(.vertical, 12)
            case .failed(let reason):
                problem(AppLocalization.string("Couldn't check for updates: \(reason)", table: .bots)).padding(.vertical, 12)
            case .found(let check):
                if check.updates.isEmpty, check.problems.isEmpty {
                    done(AppLocalization.string("Plugins are up to date.", table: .bots)).padding(.vertical, 12)
                }
                ForEach(Array(check.updates.enumerated()), id: \.element.id) { index, item in
                    CapabilityCardRow(divided: index > 0) { pluginRow(item) }
                }
                if !pending.isEmpty {
                    Button {
                        Haptics.selection()
                        let items = picked, pressed = store.generation
                        Task { await store.updatePlugins(items, generation: pressed) }
                    } label: {
                        Label(AppLocalization.string("Update Selected (\(picked.count))", table: .bots), systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.settingsPrimary)
                    .disabled(picked.isEmpty || store.pluginUpdatesRunning || !appState.canChangeCapabilities)
                    .padding(.vertical, 10)
                    .accessibilityIdentifier("capabilities.updates.plugins")
                }
                ForEach(Array(check.problems.enumerated()), id: \.element.id) { index, row in
                    CapabilityCardRow(divided: index > 0 || !check.updates.isEmpty) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: row.name).scaledFont(.subheadline.weight(.semibold))
                            problem(AppLocalization.string("Couldn't check for updates: \(row.reason)", table: .bots))
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            case nil:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func pluginRow(_ item: PluginUpdateItem) -> some View {
        let run = store.pluginUpdateRuns[item.id]
        let canPick = run?.canRun ?? true
        HStack(alignment: .center, spacing: 10) {
            if canPick {
                let on = !unpicked.contains(item.id)
                Button {
                    if on { unpicked.insert(item.id) } else { unpicked.remove(item.id) }
                } label: {
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: on ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(on ? Color.conduitAccent : Color.secondary)
                            .scaledFont(.title3)
                            .accessibilityHidden(true)
                        pluginText(item, run: run)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.pluginUpdatesRunning)
                .accessibilityAddTraits(on ? .isSelected : [])
            } else {
                pluginText(item, run: run)
                    .frame(minHeight: 44)
                if case .needsApproval = run {
                    Button(AppLocalization.string("Review Update", table: .bots)) { approving = item }
                        .scaledFont(.subheadline.weight(.semibold))
                        .frame(minHeight: 44)
                        .disabled(store.pluginUpdatesRunning || !appState.canChangeCapabilities)
                }
            }
        }
    }

    private func pluginText(_ item: PluginUpdateItem, run: PluginUpdateRun?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: item.name)
                .scaledFont(.subheadline.weight(.semibold))
            switch run {
            case .running: working(AppLocalization.string("Updating…"))
            case .updated: done(AppLocalization.string("Updated", table: .bots))
            case .upToDate: done(AppLocalization.string("\(item.name) is up to date.", table: .bots))
            case .needsApproval: note(AppLocalization.string("The new version asks for more. Review it to update.", table: .bots))
            case .failed(let reason): problem(reason)
            case nil: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func approvalText(_ item: PluginUpdateItem) -> String {
        guard case .needsApproval(let lines) = store.pluginUpdateRuns[item.id], !lines.isEmpty else {
            return AppLocalization.string("The new version adds what the installed one doesn't have. Apply it only if you trust it.", table: .bots)
        }
        let added = lines.joined(separator: "\n")
        return AppLocalization.string("The new version adds what the installed one doesn't have. Apply it only if you trust it:\n\n\(added)", table: .bots)
    }

    // MARK: Lines

    private func names(_ names: [String]) -> String {
        names.formatted(.list(type: .and).locale(AppLocalization.formattingLocale))
    }

    private func working(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            note(text)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private func done(_ text: String) -> some View {
        Label(text, systemImage: "checkmark.circle")
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func problem(_ text: String) -> some View {
        Text(verbatim: text)
            .scaledFont(.footnote)
            .foregroundStyle(.red)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
