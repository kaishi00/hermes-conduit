//
//  CapabilityUpdateViews.swift
//  Conduit
//
//  Check for Updates' answer, in one sheet for every tab: the hub skills
//  and plugins Hermes says have a newer version, each selectable (Select
//  All, or one by one), then Apply Updates runs the selected ones: hub
//  skills through their one update, plugins one by one through theirs.
//  A plugin that needs a review only its page gives ends saying so; its
//  page's Update walks that review. Hermes core and the Conduit plugin
//  keep their own checks (Settings > Connection and > Conduit plugin).
//

import SwiftUI

/// The items the sheet lists: what the checks found, with a plugin already
/// updated since dropped (the store's list is the freshest).
enum CapabilityUpdateItems {
    struct SkillItem: Equatable {
        let skill: HubSkillUpdate
        var id: String { skill.id }
        var name: String { skill.name }
    }

    struct PluginItem: Equatable {
        let check: PluginUpdateCheckRow
        let plugin: AgentPluginRow?
        var id: String { check.name }
        var name: String { check.name }
        /// Its page can update it; a check row with no installed row (or a
        /// bundled one) has nothing to run here.
        var canApply: Bool { plugin?.canUpdate == true }
    }

    static func skills(_ state: HubSkillUpdatesState?) -> [SkillItem] {
        guard case .found(let rows) = state else { return [] }
        return rows.map(SkillItem.init(skill:))
    }

    static func plugins(_ state: PluginCheckUpdatesState?, installed: [AgentPluginRow]) -> [PluginItem] {
        guard case .found(let rows) = state else { return [] }
        return rows.compactMap { row in
            guard row.hasUpdate else { return nil }
            let plugin = installed.first { $0.name == row.name || $0.folderName == row.name }
            return PluginItem(check: row, plugin: plugin)
        }
    }
}

/// Applying the sheet's selection, one run at a time.
@MainActor
final class CapabilityUpdateApplier: ObservableObject {
    @Published private(set) var applying = false
    @Published private(set) var outcomes: [String: CapabilityApplyOutcome] = [:]

    /// Hub skills (Hermes updates them all in one run, so the single run
    /// carries every selected skill), then each selected plugin in turn.
    /// A switch mid-run ends what it reached; the store's generation then
    /// differs, so the sheet's items are stale and it shows none.
    func apply(skills: [CapabilityUpdateItems.SkillItem], plugins: [CapabilityUpdateItems.PluginItem],
               store: CapabilitiesStore, generation: Int) async {
        applying = true
        defer { applying = false }
        outcomes = [:]
        if !skills.isEmpty {
            let updated = await store.updateHubSkills()
            guard store.generation == generation else { return }
            for skill in skills {
                outcomes["skill:\(skill.id)"] = updated ? .updated : .notUpdated(outcomeNote(store: store))
            }
        }
        for item in plugins {
            guard store.generation == generation, let plugin = item.plugin else { continue }
            outcomes["plugin:\(item.id)"] = await store.applyPluginUpdate(plugin)
        }
    }

    private func outcomeNote(store: CapabilitiesStore) -> String {
        if case .failed(let reason) = store.skillsUpdate { return reason }
        return AppLocalization.string("The update didn't finish.", table: .bots)
    }
}

struct CapabilityUpdateSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    let store: CapabilitiesStore
    let canChange: Bool
    let refreshSkills: () async -> Void

    @State private var selectedSkills: Set<String> = []
    @State private var selectedPlugins: Set<String> = []
    @StateObject private var applier = CapabilityUpdateApplier()

    private var skillItems: [CapabilityUpdateItems.SkillItem] {
        CapabilityUpdateItems.skills(store.hubSkillUpdates)
    }

    private var pluginItems: [CapabilityUpdateItems.PluginItem] {
        CapabilityUpdateItems.plugins(store.pluginCheck, installed: store.plugins)
    }

    private var applying: Bool { applier.applying || store.skillsUpdate == .running }

    /// Items not yet run (or run and not updated): what Apply acts on.
    private var pendingSkills: [CapabilityUpdateItems.SkillItem] {
        skillItems.filter { applier.outcomes["skill:\($0.id)"] != .updated }
    }

    private var pendingPlugins: [CapabilityUpdateItems.PluginItem] {
        pluginItems.filter { applier.outcomes["plugin:\($0.id)"] != .updated }
    }

    private var allSelected: Bool {
        !pendingSkills.isEmpty && pendingSkills.allSatisfy { selectedSkills.contains($0.id) }
            && pendingPlugins.allSatisfy { selectedPlugins.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if store.hubSkillUpdates == nil && store.pluginCheck == nil {
                        Text(AppLocalization.string("Everything is up to date.", table: .bots))
                            .scaledFont(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !skillItems.isEmpty {
                        section(title: AppLocalization.string("Hub skills", table: .bots)) {
                            ForEach(skillItems) { item in
                                itemRow(name: item.name, key: "skill:\(item.id)", selected: $selectedSkills, id: item.id)
                            }
                        }
                    }
                    if !pluginItems.isEmpty {
                        section(title: AppLocalization.string("Plugins", table: .bots)) {
                            ForEach(pluginItems) { item in
                                itemRow(name: item.name, key: "plugin:\(item.id)", selected: $selectedPlugins, id: item.id, canApply: item.canApply)
                            }
                        }
                    }
                    if store.pluginsNeedRestart {
                        Text(AppLocalization.string("Restart the gateway to apply plugin updates.", table: .bots))
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
            }
            .navigationTitle(AppLocalization.string("Ready to update", table: .bots))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(allSelected ? AppLocalization.string("Deselect All", table: .bots) : AppLocalization.string("Select All", table: .bots)) {
                        toggleAll()
                    }
                    .disabled(applying || (pendingSkills.isEmpty && pendingPlugins.isEmpty))
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !pendingSkills.isEmpty || !pendingPlugins.isEmpty {
                    applyBar
                }
            }
            .onAppear {
                selectedSkills = Set(pendingSkills.map(\.id))
                selectedPlugins = Set(pendingPlugins.filter(\.canApply).map(\.id))
            }
        }
    }

    private func section<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: title)
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func itemRow(name: String, key: String, selected: Binding<Set<String>>, id: String, canApply: Bool = true) -> some View {
        let isOn = selected.wrappedValue.contains(id)
        return HStack(spacing: 10) {
            Button {
                if isOn { selected.wrappedValue.remove(id) } else { selected.wrappedValue.insert(id) }
            } label: {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isOn ? Color.conduitAccent : Color.secondary)
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .disabled(applying || !canApply || applier.outcomes[key] == .updated)
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityValue(isOn ? AppLocalization.string("Selected for update", table: .bots) : AppLocalization.string("Not selected for update", table: .bots))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .scaledFont(.subheadline.weight(.semibold))
                if !canApply {
                    Text(AppLocalization.string("Update it from its page.", table: .bots))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                } else if let outcome = applier.outcomes[key] {
                    Text(verbatim: outcome.verbatim)
                        .scaledFont(.caption)
                        .foregroundStyle(outcome == .updated ? Color.green : Color.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
    }

    private var applyBar: some View {
        let skills = pendingSkills.filter { selectedSkills.contains($0.id) }
        let plugins = pendingPlugins.filter { selectedPlugins.contains($0.id) && $0.canApply }
        let count = skills.count + plugins.count
        return VStack(spacing: 8) {
            Button {
                apply(skills: skills, plugins: plugins)
            } label: {
                if applying {
                    ProgressView().controlSize(.small)
                } else {
                    Label(AppLocalization.string("Apply Updates (%lld)", table: .bots), systemImage: "arrow.down.circle")
                }
            }
            .buttonStyle(.settingsPrimary)
            .disabled(applying || count == 0 || !canChange)
            .accessibilityIdentifier("capabilities.updates.apply")
            if !skillItems.isEmpty {
                Text(AppLocalization.string("Hub skills update together: Hermes updates every hub skill with a newer version.", table: .bots))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(16)
        .background(.ultraThinMaterial)
    }

    private func toggleAll() {
        if allSelected {
            selectedSkills = []
            selectedPlugins = []
        } else {
            selectedSkills = Set(pendingSkills.map(\.id))
            selectedPlugins = Set(pendingPlugins.filter(\.canApply).map(\.id))
        }
    }

    private func apply(skills: [CapabilityUpdateItems.SkillItem], plugins: [CapabilityUpdateItems.PluginItem]) {
        Haptics.selection()
        let generation = store.generation
        Task {
            await applier.apply(skills: skills, plugins: plugins, store: store, generation: generation)
            if store.generation == generation {
                let anyUpdated = skills.isEmpty ? false : applier.outcomes.values.contains(.updated)
                if anyUpdated || plugins.contains(where: { applier.outcomes["plugin:\($0.id)"] == .updated }) {
                    Haptics.success()
                    await refreshSkills()
                }
            }
        }
    }
}
