//
//  CapabilityPluginsTab.swift
//  Conduit
//
//  Settings > Skills & tools > Plugins, the agent half of Hermes Desktop's
//  Plugins tab: the plugins installed for the profile with their switches
//  (each bot keeps its own, and changes them from its own tab),
//  each with a page to update or uninstall it, then Hermes' plugin catalog
//  to install from (its featured shelf and Browse All, PluginCatalogViews). A change Hermes applies on the gateway's next start
//  offers Restart Gateway.
//

import SwiftUI

struct CapabilityPluginsTab: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let store: CapabilitiesStore
    let query: String
    @State private var message: String?
    @State private var pendingInstall: PluginCatalogEntry?
    @State private var rowsMemo = CapabilityListMemo<RowsInput, Rows>()

    private struct RowsInput: Equatable {
        let plugins: [AgentPluginRow]
        let catalog: [PluginCatalogEntry]
        let records: PluginProfileRecords?
        let query: String
    }

    private struct Rows {
        let installed: [AgentPluginRow]
        let catalog: [PluginCatalogEntry]
        /// Each installed plugin's catalog entry, by plugin id.
        let entries: [AgentPluginRow.ID: PluginCatalogEntry]
    }

    private var currentRows: Rows {
        rowsMemo.value(for: RowsInput(plugins: store.plugins, catalog: store.pluginCatalog, records: store.pluginRecords, query: query)) { input in
            let installed = CapabilityPluginFilter.installed(input.plugins, query: input.query)
            var entries: [AgentPluginRow.ID: PluginCatalogEntry] = [:]
            for plugin in installed {
                entries[plugin.id] = PluginCatalogEntry.entry(for: plugin, in: input.catalog, records: input.records)
            }
            return Rows(
                installed: installed,
                catalog: CapabilityPluginFilter.catalog(input.catalog, query: input.query),
                entries: entries
            )
        }
    }

    /// The catalog is being read, or its read failed, with none shown.
    private var catalogUnread: Bool { store.pluginCatalogLoading || store.pluginCatalogFailed }

    private var catalogStatusSection: some View {
        CapabilitySection(
            title: AppLocalization.string("Plugin catalog"),
            symbol: "shippingbox",
            tint: .conduitAura
        ) {
            if store.pluginCatalogLoading {
                CapabilityLoadingRow()
            } else {
                CapabilityLoadFailedRow { await store.loadPlugins() }
            }
        }
    }

    var body: some View {
        let rows = currentRows
        let installed = rows.installed
        let catalog = rows.catalog
        CapabilityTabScroll(refresh: { await store.loadPlugins() }) {
            if !store.pluginsLoaded && !store.showsKept.contains(.plugins) {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
            } else if let error = store.pluginsError, store.plugins.isEmpty {
                CapabilityEmptyState(
                    title: AppLocalization.string("Couldn't load agent plugins", table: .bots),
                    symbol: "exclamationmark.triangle",
                    message: error
                ) {
                    Task { await store.loadPlugins() }
                }
            } else {
                if let error = store.pluginsError {
                    CapabilityRefreshBanner(message: error)
                }
                if store.offersPluginRestart {
                    // The card watches the restart, so this tab doesn't
                    // observe AppState.
                    PluginRestartCard {
                        store.gatewayRestartEnded()
                    }
                }
                if let message {
                    Text(verbatim: message)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }
                // The catalog leads, as Apps does on Connectors: it would
                // otherwise wait below every installed plugin.
                if query.isEmpty, !store.pluginCatalog.isEmpty {
                    PluginCatalogShelf(store: store)
                } else if query.isEmpty, catalogUnread {
                    catalogStatusSection
                }
                CapabilitySection(
                    title: AppLocalization.string("Installed"),
                    symbol: "puzzlepiece.extension",
                    footer: AppLocalization.string("Plugins extend the agent with tools, hooks and providers.", table: .bots)
                ) {
                    if installed.isEmpty {
                        Text(verbatim: query.isEmpty ? AppLocalization.string("No agent plugins installed for this profile.", table: .bots) : AppLocalization.string("Nothing matches “\(query)”."))
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(Array(installed.enumerated()), id: \.element.id) { index, plugin in
                            CapabilityCardRow(divided: index > 0) {
                                AgentPluginListRow(
                                    plugin: plugin,
                                    catalogEntry: rows.entries[plugin.id],
                                    store: store
                                ) { error in
                                    message = error
                                }
                            }
                        }
                    }
                }
                if !query.isEmpty, store.pluginCatalog.isEmpty, catalogUnread {
                    // A search says the catalog isn't read yet, after Installed.
                    catalogStatusSection
                }
                if !query.isEmpty, !catalog.isEmpty {
                    CapabilitySection(
                        title: AppLocalization.string("Plugin catalog"),
                        symbol: "shippingbox",
                        tint: .conduitAura,
                        footer: AppLocalization.string("Reviewed plugins from Hermes' catalog.", table: .bots)
                    ) {
                        ForEach(Array(catalog.enumerated()), id: \.element.id) { index, entry in
                            CapabilityCardRow(divided: index > 0) {
                                HStack(spacing: 10) {
                                    NavigationLink {
                                        PluginCatalogDetailPage(name: entry.name, store: store)
                                            .v2TabBarClearance()
                                    } label: {
                                        CapabilityRowLabel(
                                            symbol: "shippingbox",
                                            active: false,
                                            title: entry.displayName,
                                            pills: [PluginStyle.tierPill(entry.tier)],
                                            detail: entry.description
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    CapabilityRowButton(
                                        title: AppLocalization.string("Install"),
                                        busy: store.pluginBusy.contains(entry.name)
                                    ) {
                                        pendingInstall = entry
                                    }
                                    .accessibilityLabel(Text("Install \(entry.displayName)"))
                                }
                            }
                        }
                    }
                }
            }
        }
        .task(id: store.profile) {
            if !store.pluginsLoaded || !store.showsKept.isDisjoint(with: [.plugins, .pluginCatalog]) { await store.loadPlugins() }
        }
        .confirmationDialog(
            Text("Install \(pendingInstall?.displayName ?? "")?"),
            isPresented: Binding(get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } }),
            titleVisibility: .visible,
            presenting: pendingInstall
        ) { entry in
            Button(AppLocalization.string("Install")) { install(entry) }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: { entry in
            Text(verbatim: entry.capabilitySummary.isEmpty ? entry.description : entry.capabilitySummary)
        }
    }

    private func install(_ entry: PluginCatalogEntry) {
        Haptics.selection()
        message = nil
        Task {
            do {
                let outcome = try await store.installPlugin(entry)
                if !outcome.missingEnv.isEmpty {
                    message = AppLocalization.string("\(outcome.name) is installed but needs a key before it works: \(outcome.missingEnv.joined(separator: ", ")).", table: .bots)
                } else if outcome.restartRequired {
                    message = AppLocalization.string("\(outcome.name) is installed. Restart the gateway to load it.", table: .bots)
                } else {
                    Haptics.success()
                    message = AppLocalization.string("\(outcome.name) is installed and loaded.", table: .bots)
                }
            } catch {
                message = UserFacingError.message(for: error)
            }
        }
    }
}

enum PluginStyle {
    static func tierPill(_ tier: String) -> CapabilityPillModel {
        switch tier {
        case "official", "bundled": return PluginCatalogStyle.tierPill(tier: "official")
        case "verified": return PluginCatalogStyle.tierPill(tier: "verified")
        default: return PluginCatalogStyle.tierPill(tier: "community")
        }
    }

    /// Where an installed plugin came from: its catalog tier when it came
    /// from the catalog, else its source.
    static func sourcePill(_ plugin: AgentPluginRow, catalogEntry: PluginCatalogEntry?) -> CapabilityPillModel? {
        if let catalogEntry { return tierPill(catalogEntry.tier) }
        switch plugin.source {
        case "bundled": return CapabilityPillModel(text: AppLocalization.string("Built-in", table: .bots))
        case "git": return CapabilityPillModel(text: AppLocalization.string("Git", table: .bots))
        case "user": return CapabilityPillModel(text: AppLocalization.string("Local"))
        default: return nil
        }
    }

    static func version(_ plugin: AgentPluginRow) -> String? {
        plugin.version.map { "v\($0)" }
    }
}

private struct AgentPluginListRow: View {
    let plugin: AgentPluginRow
    let catalogEntry: PluginCatalogEntry?
    let store: CapabilitiesStore
    let onError: (String?) -> Void

    private var pills: [CapabilityPillModel] {
        var pills = [PluginStyle.sourcePill(plugin, catalogEntry: catalogEntry)].compactMap { $0 }
        if catalogEntry?.updateAvailable == true {
            pills.append(CapabilityPillModel(text: AppLocalization.string("Update available", table: .bots), tint: .conduitAccent))
        }
        if plugin.authRequired {
            pills.append(CapabilityPillModel(text: AppLocalization.string("Needs sign-in"), tint: .orange))
        }
        return pills
    }

    var body: some View {
        HStack(spacing: 10) {
            NavigationLink {
                AgentPluginDetailPage(name: plugin.name, store: store)
                    .v2TabBarClearance()
            } label: {
                CapabilityRowLabel(
                    symbol: "puzzlepiece.extension",
                    active: plugin.isEnabled,
                    title: plugin.name,
                    subtitle: PluginStyle.version(plugin),
                    pills: pills,
                    detail: plugin.description
                )
            }
            .buttonStyle(.plain)
            if store.pluginBusy.contains(plugin.name) {
                ProgressView().controlSize(.small)
            } else {
                Toggle(isOn: Binding(
                    get: { plugin.isEnabled },
                    set: { enabled in
                        onError(nil)
                        Task {
                            do {
                                try await store.setPluginEnabled(plugin, enabled: enabled)
                            } catch {
                                onError(UserFacingError.message(for: error))
                            }
                        }
                    }
                )) {
                    Text(verbatim: plugin.name)
                }
                .labelsHidden()
                .tint(.conduitAccent)
            }
        }
    }
}

/// Restart Gateway, offered after a plugin change Hermes applies on the
/// gateway's next start.
struct PluginRestartCard: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @State private var confirmingRestart = false
    /// A restart just ended, and for now the card says only that.
    @State private var restarted = false
    /// Lets go of what a finished restart applied.
    var onRestarted: () -> Void = {}
    /// How long the card says "Gateway restarted" before it goes. A sheet over
    /// the tab has a card of its own, drawn apart from this one: gone at once,
    /// either could take the other's announcement with it.
    private static let outcomeStays: Duration = .seconds(2)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !restarted {
                Label(AppLocalization.string("Restart the gateway to apply plugin changes.", table: .bots), systemImage: "arrow.triangle.2.circlepath")
                    .scaledFont(.subheadline.weight(.semibold))
                Button {
                    confirmingRestart = true
                } label: {
                    Label(AppLocalization.string("Restart Gateway"), systemImage: "restart")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .frame(minHeight: 44)
                }
                .disabled(!appState.canRestartGateway)
                .conduitGlassControl(cornerRadius: 16, tint: .orange.opacity(0.12))
            }
            GatewayRestartStatusView()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .settingsCard()
        .gatewayRestartConfirmation(isPresented: $confirmingRestart)
        .onChange(of: appState.activeGatewayRestart) { _, state in
            guard case .restarted = state else {
                // Its outcome was dismissed: nothing is left to say.
                if restarted, state == .idle {
                    onRestarted()
                    restarted = false
                }
                return
            }
            restarted = true
            Task {
                try? await Task.sleep(for: Self.outcomeStays)
                onRestarted()
                // A change that landed since the restart began still asks.
                restarted = false
            }
        }
        // Update Hermes restarts it too, and has a row of its own to say so.
        .onChange(of: appState.activeHermesUpdate) { _, state in
            if case .updated = state { onRestarted() }
        }
        // One that ended while this card wasn't on screen.
        .onAppear { onRestarted() }
    }
}

private struct PluginConsent: Identifiable {
    var id: String { plugin.name }
    let plugin: AgentPluginRow
    let lines: [String]
}

/// A plugin's page: what it is, its switch, Update and Uninstall.
struct AgentPluginDetailPage: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    let name: String
    let store: CapabilitiesStore
    @State private var message: String?
    @State private var confirmingRemove = false
    @State private var consent: PluginConsent?

    private var plugin: AgentPluginRow? { store.plugins.first { $0.name == name } }

    var body: some View {
        SettingsDetailContainer {
            if let plugin {
                let catalogEntry = store.catalogEntry(for: plugin)
                let busy = store.pluginBusy.contains(plugin.name)
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Text(verbatim: plugin.name)
                            .scaledFont(.title3.weight(.semibold))
                        if let version = PluginStyle.version(plugin) {
                            Text(verbatim: version)
                                .scaledFont(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !plugin.description.isEmpty {
                        Text(verbatim: plugin.description)
                            .scaledFont(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let pill = PluginStyle.sourcePill(plugin, catalogEntry: catalogEntry) {
                        CapabilityPill(text: pill.text, tint: pill.tint)
                    }
                    if plugin.authRequired {
                        Text(verbatim: plugin.authCommand.map { AppLocalization.string("It needs a sign-in on your host: \($0)", table: .bots) }
                            ?? AppLocalization.string("It needs a sign-in on your host.", table: .bots))
                            .scaledFont(.footnote)
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                    }
                    Toggle(isOn: Binding(
                        get: { plugin.isEnabled },
                        set: { enabled in
                            message = nil
                            Task {
                                do {
                                    try await store.setPluginEnabled(plugin, enabled: enabled)
                                } catch {
                                    message = UserFacingError.message(for: error)
                                }
                            }
                        }
                    )) {
                        Text("Turned on")
                            .scaledFont(.subheadline.weight(.semibold))
                    }
                    .tint(.conduitAccent)
                    .disabled(busy)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .settingsCard()
                if store.offersPluginRestart {
                    PluginRestartCard {
                        store.gatewayRestartEnded()
                    }
                }
                if let message {
                    Text(verbatim: message)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }
                PluginSettingsSection(pluginName: plugin.name, store: store)
                if plugin.canUpdate {
                    Button {
                        update(plugin, accept: false)
                    } label: {
                        Label(
                            busy ? AppLocalization.string("Updating…")
                                : catalogEntry?.updateAvailable == true ? AppLocalization.string("Update") : AppLocalization.string("Check for Update", table: .bots),
                            systemImage: "arrow.down.circle"
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .frame(minHeight: 44)
                    }
                    .disabled(busy)
                    .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.14))
                }
                if plugin.canRemove {
                    Button(role: .destructive) {
                        confirmingRemove = true
                    } label: {
                        Label(AppLocalization.string("Uninstall", table: .bots), systemImage: "trash")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .frame(minHeight: 44)
                    }
                    .disabled(busy)
                    .conduitGlassControl(cornerRadius: 16, tint: .red.opacity(0.12))
                }
            } else {
                Text("This plugin isn't installed anymore.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
        }
        .navigationTitle(Text(verbatim: name))
        .confirmationDialog(
            Text("Uninstall \(name)?"),
            isPresented: $confirmingRemove,
            titleVisibility: .visible
        ) {
            Button(AppLocalization.string("Uninstall", table: .bots), role: .destructive) { remove() }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: {
            Text("This deletes the plugin's files from your host. Restart the gateway to unload it. You can install it again from the catalog.")
        }
        .alert(
            Text("\(name) asks for more"),
            isPresented: Binding(get: { consent != nil }, set: { if !$0 { consent = nil } }),
            presenting: consent
        ) { consent in
            Button(AppLocalization.string("Apply Update", table: .bots)) { update(consent.plugin, accept: true) }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: { consent in
            let added = consent.lines.joined(separator: "\n")
            if added.isEmpty {
                Text(verbatim: AppLocalization.string("The new version adds what the installed one doesn't have. Apply it only if you trust it.", table: .bots))
            } else {
                Text(verbatim: AppLocalization.string("The new version adds what the installed one doesn't have. Apply it only if you trust it:\n\n\(added)", table: .bots))
            }
        }
    }

    private func update(_ plugin: AgentPluginRow, accept: Bool) {
        Haptics.selection()
        message = nil
        Task {
            do {
                switch try await store.updatePlugin(plugin, acceptCapabilities: accept) {
                case .upToDate:
                    message = AppLocalization.string("\(plugin.name) is up to date.", table: .bots)
                case .updated(let restartRequired):
                    Haptics.success()
                    message = restartRequired
                        ? AppLocalization.string("\(plugin.name) is updated. Restart the gateway to apply it.", table: .bots)
                        : AppLocalization.string("\(plugin.name) is updated.", table: .bots)
                case .needsConsent(let lines):
                    consent = PluginConsent(plugin: plugin, lines: lines)
                }
            } catch is CancellationError {
                return
            } catch {
                message = UserFacingError.message(for: error)
            }
        }
    }

    private func remove() {
        guard let plugin else { return }
        Task {
            do {
                try await store.removePlugin(plugin)
                Haptics.success()
                dismiss()
            } catch {
                message = UserFacingError.message(for: error)
            }
        }
    }
}
