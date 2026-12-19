//
//  CapabilityConnectorsTab.swift
//  Conduit
//
//  Settings > Skills & tools > Connectors, as Hermes Desktop's Connectors
//  tab: the apps signed in through Nous Portal at the top
//  (HostedAppsViews.swift), then the MCP servers on the host: the ones
//  that are on (tested live, broken ones first), the catalog's servers to
//  install, and the ones that are off. Add MCP Server writes one the
//  catalog doesn't list. Each server's page tests it, signs it in, lists
//  its tools and removes it.
//

import SwiftUI

struct CapabilityConnectorsTab: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let store: CapabilitiesStore
    let query: String
    @EnvironmentObject private var appState: AppState
    @State private var installing: ConnectorCatalogEntry?
    @State private var actionError: String?
    @State private var hostedApps = HostedAppsModel()
    /// The profile and dashboard showing when Add MCP Server was pressed:
    /// the sheet writes there or nowhere.
    @State private var addTarget: AddTarget?
    /// A server just added: its page opens, to test or sign in.
    @State private var opened: String?

    private var states: [String: ConnectorState] {
        Dictionary(store.servers.map { server in
            (server.name, ConnectorState.of(server, probe: store.probes[server.name], probing: store.probing.contains(server.name)))
        }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        let states = self.states
        let groups = ConnectorGrouping.groups(
            servers: store.servers,
            catalog: store.connectorCatalog,
            states: states,
            query: query
        )
        CapabilityTabScroll(refresh: { await reload(force: true) }) {
            HostedAppsSection(model: hostedApps, query: query)
            if store.connectorsLoaded || store.showsKept.contains(.connectors) {
                addServerButton
            }
            if !store.connectorsLoaded && !store.showsKept.contains(.connectors) {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
            } else if let error = store.connectorsError, store.servers.isEmpty {
                CapabilityEmptyState(
                    title: AppLocalization.string("Couldn't read the MCP servers", table: .bots),
                    symbol: "exclamationmark.triangle",
                    message: error
                ) {
                    Task { await reload(force: false) }
                }
            } else if groups.connected.isEmpty && groups.available.isEmpty && groups.off.isEmpty {
                CapabilityEmptyState(
                    title: query.isEmpty ? AppLocalization.string("No connectors yet", table: .bots) : AppLocalization.string("No matching connectors", table: .bots),
                    symbol: "point.3.connected.trianglepath.dotted",
                    message: query.isEmpty
                        ? AppLocalization.string("Add an MCP server above, or install one from the catalog when it lists some.", table: .bots)
                        : AppLocalization.string("Nothing matches “\(query)”.")
                )
            } else {
                if let error = store.connectorsError {
                    CapabilityRefreshBanner(message: error)
                }
                if let actionError {
                    Text(verbatim: actionError)
                        .scaledFont(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 16)
                }
                if !groups.connected.isEmpty {
                    CapabilitySection(
                        title: AppLocalization.string("Connected"),
                        symbol: "bolt.horizontal.circle",
                        footer: AppLocalization.string("Each server is tested when this page opens. Changes apply to new sessions.", table: .bots)
                    ) {
                        serverRows(groups.connected, states: states)
                    }
                }
                if !groups.available.isEmpty {
                    CapabilitySection(
                        title: AppLocalization.string("Available", table: .bots),
                        symbol: "square.grid.2x2",
                        tint: .conduitAura,
                        footer: AppLocalization.string("From Hermes' MCP catalog.", table: .bots)
                    ) {
                        ForEach(Array(groups.available.enumerated()), id: \.element.id) { index, entry in
                            CapabilityCardRow(divided: index > 0) {
                                ConnectorCatalogRow(entry: entry, store: store) {
                                    install(entry)
                                }
                            }
                        }
                    }
                }
                if !groups.off.isEmpty {
                    CapabilitySection(
                        title: AppLocalization.string("Turned off", table: .bots),
                        symbol: "moon",
                        tint: .secondary,
                        footer: AppLocalization.string("Sign-ins and keys are kept.", table: .bots)
                    ) {
                        serverRows(groups.off, states: states)
                    }
                }
            }
        }
        .task(id: appState.hostedAppsScope) {
            hostedApps.show(appState)
            guard appState.isConnected else { return }
            await hostedApps.reload(appState)
        }
        .task(id: store.profile) {
            if !store.connectorsLoaded || !store.showsKept.isDisjoint(with: [.connectors, .connectorCatalog]) { await store.loadConnectors() }
            await store.probeServers()
        }
        .sheet(item: $installing) { entry in
            ConnectorInstallSheet(entry: entry) { env in
                Task { await store.installConnector(entry, env: env) }
            }
        }
        .sheet(item: $addTarget) { target in
            addSheet(target)
        }
        .onChange(of: appState.activeDashboardID) { _, _ in
            installing = nil
            addTarget = nil
        }
        .navigationDestination(item: $opened) { name in
            ConnectorDetailPage(name: name, store: store)
                .v2TabBarClearance()
        }
    }

    /// Writes go to Hermes' own list, never over the kept one, and need
    /// the gateway, where Hermes adds servers.
    private var canAddServer: Bool {
        appState.isConnected && appState.client != nil
            && store.serves(appState.currentCapabilitiesOwner)
            && !store.showsKept.contains(.connectors)
    }

    private var addServerButton: some View {
        Button {
            Haptics.selection()
            actionError = nil
            addTarget = AddTarget(owner: appState.currentCapabilitiesOwner, generation: store.generation, profile: store.profile)
        } label: {
            Label(AppLocalization.string("Add MCP Server", table: .bots), systemImage: "plus")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .frame(minHeight: 44)
        }
        .disabled(!canAddServer)
        .conduitGlassControl(cornerRadius: 16, tint: .conduitAura.opacity(0.12))
    }

    private struct AddTarget: Identifiable {
        let id = UUID()
        let owner: CapabilitySnapshotOwner
        let generation: Int
        let profile: String
    }

    /// Add MCP Server for the profile and dashboard showing when it was
    /// pressed: after a switch it writes nothing.
    private func addSheet(_ target: AddTarget) -> some View {
        let owner = target.owner
        let generation = target.generation
        let profile = target.profile
        return ConnectorAddSheet(profileName: appState.profileDisplayName(profile)) { name, entry, bearerToken in
            guard store.generation == generation, store.serves(owner),
                  appState.currentCapabilitiesOwner == owner else {
                throw CapabilitiesStoreError.profileChanged
            }
            _ = try await appState.addCustomMcpServer(profile: profile, name: name, entry: entry, bearerToken: bearerToken)
            // Hermes' list brings it before its page opens.
            await store.serverAdded(name, entry: entry, generation: generation)
        } onAdded: { name in
            guard store.generation == generation else { return }
            opened = name
        }
    }

    private func serverRows(_ servers: [ConnectorServer], states: [String: ConnectorState]) -> some View {
        ForEach(Array(servers.enumerated()), id: \.element.id) { index, server in
            CapabilityCardRow(divided: index > 0) {
                ConnectorServerRow(
                    server: server,
                    state: states[server.name] ?? .unknown,
                    catalogEntry: store.connectorCatalog.first { $0.name == server.name },
                    store: store
                ) { error in
                    actionError = error
                }
            }
        }
    }

    /// Reads the servers again, then tests them: all of them on a pull to
    /// refresh, the ones not tested lately otherwise.
    private func reload(force: Bool) async {
        async let apps: Void = hostedApps.reload(appState)
        await store.loadConnectors()
        await apps
        await store.probeServers(force: force)
    }

    /// An entry that asks for nothing installs in one tap; one with keys
    /// asks for them first.
    private func install(_ entry: ConnectorCatalogEntry) {
        Haptics.selection()
        store.clearConnectorInstallFailure(entry.name)
        if entry.requiredEnv.isEmpty {
            Task { await store.installConnector(entry, env: [:]) }
        } else {
            installing = entry
        }
    }
}

enum ConnectorStyle {
    static func symbol(_ server: ConnectorServer) -> String {
        if server.isFromPlugin { return "puzzlepiece.extension" }
        switch server.transport {
        case "http": return "globe"
        case "stdio": return "terminal"
        default: return "point.3.connected.trianglepath.dotted"
        }
    }

    /// MCP · Plugin x, MCP · Catalog or MCP · Custom, as Desktop says it.
    static func kind(_ server: ConnectorServer, inCatalog: Bool) -> String {
        if let plugin = server.plugin {
            return plugin.isEmpty ? AppLocalization.string("MCP · Plugin", table: .bots) : AppLocalization.string("MCP · Plugin \(plugin)", table: .bots)
        }
        return inCatalog ? AppLocalization.string("MCP · Catalog", table: .bots) : AppLocalization.string("MCP · Custom", table: .bots)
    }

    static func word(_ state: ConnectorState) -> String? {
        switch state {
        case .off: return AppLocalization.string("Off")
        case .checking: return AppLocalization.string("Checking…")
        case .unknown: return nil
        case .on(let toolCount): return toolCount > 0 ? AppLocalization.string("\(toolCount) tools") : AppLocalization.string("On")
        case .needsSignIn: return AppLocalization.string("Needs sign-in")
        case .failed: return AppLocalization.string("Error")
        }
    }

    static func dot(_ state: ConnectorState) -> Color? {
        switch state {
        case .off, .unknown: return nil
        case .checking: return .secondary
        case .on: return .green
        case .needsSignIn: return .orange
        case .failed: return .red
        }
    }

    /// The line under the name: why it's broken, or what it is.
    static func detail(_ server: ConnectorServer, state: ConnectorState, catalogEntry: ConnectorCatalogEntry?) -> String? {
        switch state {
        case .failed(let error) where !error.isEmpty:
            return error
        case .needsSignIn:
            return AppLocalization.string("Sign in to let this server answer.", table: .bots)
        default:
            if let description = catalogEntry?.description, !description.isEmpty { return description }
            return server.url ?? server.command
        }
    }
}

private struct ConnectorServerRow: View {
    let server: ConnectorServer
    let state: ConnectorState
    let catalogEntry: ConnectorCatalogEntry?
    let store: CapabilitiesStore
    let onError: (String?) -> Void

    var body: some View {
        HStack(spacing: 10) {
            NavigationLink {
                ConnectorDetailPage(name: server.name, store: store)
                    .v2TabBarClearance()
            } label: {
                CapabilityRowLabel(
                    symbol: ConnectorStyle.symbol(server),
                    active: server.enabled,
                    title: server.name,
                    subtitle: ConnectorStyle.kind(server, inCatalog: catalogEntry != nil),
                    detail: ConnectorStyle.detail(server, state: state, catalogEntry: catalogEntry),
                    meta: ConnectorStyle.word(state),
                    metaDot: ConnectorStyle.dot(state)
                )
            }
            .buttonStyle(.plain)
            if !server.isFromPlugin {
                Toggle(isOn: Binding(
                    get: { server.enabled },
                    set: { enabled in
                        onError(nil)
                        Task {
                            do {
                                try await store.setServerEnabled(server.name, enabled: enabled)
                            } catch {
                                onError(UserFacingError.message(for: error))
                            }
                        }
                    }
                )) {
                    Text(verbatim: server.name)
                }
                .labelsHidden()
                .tint(.conduitAccent)
            }
        }
    }
}

private struct ConnectorCatalogRow: View {
    let entry: ConnectorCatalogEntry
    let store: CapabilitiesStore
    let install: () -> Void

    private var state: CapabilityInstallState? { store.connectorInstalls[entry.name] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                CapabilityRowLabel(
                    symbol: entry.transport == "http" ? "globe" : "terminal",
                    active: false,
                    title: entry.name,
                    subtitle: AppLocalization.string("MCP · Catalog", table: .bots),
                    pills: entry.authType == "oauth" ? [CapabilityPillModel(text: AppLocalization.string("Sign-in", table: .bots))] : [],
                    detail: entry.description
                )
                CapabilityRowButton(title: AppLocalization.string("Install"), busy: state == .running, action: install)
                    .accessibilityLabel(Text("Install \(entry.name)"))
            }
            if case .failed(let reason) = state {
                Text(verbatim: reason)
                    .scaledFont(.caption)
                    .foregroundStyle(.red)
                    .padding(.leading, 41)
                    .padding(.bottom, 8)
            }
        }
    }
}

/// A catalog connector's keys, set or replaced from its page. Hermes keeps
/// them in the profile's `.env`, which the server's config already reads
/// (`${VAR}`), so the config isn't touched. Write-only: nothing is shown.
struct ConnectorKeysSection: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let name: String
    let fields: [ConnectorCatalogEntry.EnvField]
    let store: CapabilitiesStore
    @State private var drafts: [String: String] = [:]
    @State private var saving = false
    @State private var note: String?

    /// The keys a catalog entry signs in with, or nil when it takes none
    /// (an OAuth server signs in instead).
    static func fields(_ entry: ConnectorCatalogEntry) -> [ConnectorCatalogEntry.EnvField]? {
        guard entry.authType == "api_key", !entry.requiredEnv.isEmpty else { return nil }
        return entry.requiredEnv
    }

    /// What a save sends: each field typed into, trimmed.
    static func values(_ drafts: [String: String], fields: [ConnectorCatalogEntry.EnvField]) -> [String: String] {
        var values: [String: String] = [:]
        for field in fields {
            let value = (drafts[field.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { values[field.name] = value }
        }
        return values
    }

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("API key"), symbol: "key", tint: .conduitAura) {
            Text(AppLocalization.string("A key saved here replaces the one Hermes keeps for this connector. Conduit never shows it.", table: .bots))
                .scaledFont(.caption).foregroundStyle(.secondary)
            ForEach(fields) { field in
                SecureField(
                    fields.count == 1 ? AppLocalization.string("Paste API key") : field.prompt,
                    text: Binding(get: { drafts[field.name] ?? "" }, set: { drafts[field.name] = $0 })
                )
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .disabled(saving)
                .accessibilityIdentifier("capabilities.connector.key.\(field.name)")
            }
            HStack {
                if let note {
                    Text(verbatim: note).scaledFont(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { save() } label: {
                    if saving { ProgressView().accessibilityLabel(AppLocalization.string("Saving…")) } else { Text(AppLocalization.string("Save key")) }
                }
                .buttonStyle(.settingsPrimary)
                .disabled(saving || store.showsKept.contains(.connectors) || Self.values(drafts, fields: fields).isEmpty)
                .accessibilityIdentifier("capabilities.connector.key.save")
            }
        }
        // Another server's page, or another profile's store: nothing typed
        // carries over.
        .onChange(of: name) { _, _ in drafts = [:]; note = nil }
        .onChange(of: store.generation) { _, _ in drafts = [:]; note = nil }
    }

    private func save() {
        let values = Self.values(drafts, fields: fields)
        guard !values.isEmpty, !saving else { return }
        let generation = store.generation
        let name = self.name
        saving = true
        note = nil
        Task {
            var savedAny = false
            var failure: Error?
            do {
                // A key Hermes took leaves its field, so after a save that
                // failed part way the field still filled is the one not saved.
                try await store.setConnectorKeys(name, values, generation: generation) {
                    drafts[$0] = nil
                    savedAny = true
                }
            } catch {
                failure = error
            }
            // The fields come back before the test, which can take a while,
            // and nothing after this clears a later save's spinner.
            saving = false
            guard store.generation == generation else { return }
            if let failure {
                note = UserFacingError.message(for: failure)
            } else {
                drafts = [:]
                note = AppLocalization.string("Key saved")
                Haptics.success()
            }
            // Keys Hermes took before a failure are tested too, so the page
            // doesn't keep the old key's result.
            await store.testAfterKeySave(name, savedAny: failure == nil || savedAny, generation: generation)
        }
    }
}

/// A server's page: its state and switch, where it runs, test and sign-in,
/// the tools it brings, and Remove.
struct ConnectorDetailPage: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Follows a rename made in the editor.
    @State private var name: String
    let store: CapabilitiesStore
    @State private var editing = false
    /// The page's own first test has been asked for: from then on an
    /// untested server says so instead of waiting.
    @State private var firstTestAsked = false
    @State private var signInID: UUID?
    @State private var browser: BotMcpBrowserPage?
    /// Safari's dismissal is asynchronous; don't start a new attempt until
    /// its old cover has actually gone away.
    @State private var browserClosing = false
    @State private var signInTask: Task<Void, Never>?
    @State private var message: String?
    @State private var confirmingRemove = false
    @State private var removing = false

    init(name: String, store: CapabilitiesStore) {
        _name = State(initialValue: name)
        self.store = store
    }

    private var server: ConnectorServer? { store.servers.first { $0.name == name } }
    private var probe: ConnectorProbe? { store.probes[name] }
    private var catalogEntry: ConnectorCatalogEntry? { store.connectorCatalog.first { $0.name == name } }
    /// The kept list's read failed: no test comes until Hermes answers.
    private var keptListFailed: Bool { store.showsKept.contains(.connectors) && store.connectorsError != nil }

    var body: some View {
        SettingsDetailContainer {
            if let server {
                let state = ConnectorState.of(server, probe: probe, probing: store.probing.contains(name))
                // The kept copy holds only part of the address and the
                // command (#1533): they show once Hermes answers.
                let showsWhere = !store.showsKept.contains(.connectors)
                header(server, state: state)
                if showsWhere || server.enabled || !server.isFromPlugin || message != nil {
                    ConduitSettingsSection(title: AppLocalization.string("Connection"), symbol: "link", tint: .conduitAura) {
                        if showsWhere, let url = server.url {
                            SettingsMetricRow(label: AppLocalization.string("Address"), value: url, lineLimit: 2)
                        }
                        if showsWhere, let command = server.command {
                            SettingsMetricRow(label: AppLocalization.string("Command"), value: ([command] + server.args).joined(separator: " "), lineLimit: 3)
                        }
                        if server.enabled {
                            actions(server, state: state)
                        }
                        if !server.isFromPlugin {
                            Button {
                                Haptics.selection()
                                message = nil
                                editing = true
                            } label: {
                                Label(AppLocalization.string("Edit Server"), systemImage: "pencil")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: 44)
                            }
                            .conduitGlassControl(cornerRadius: 16, tint: .conduitAura.opacity(0.12))
                        }
                        if let message {
                            Text(verbatim: message)
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if !server.isFromPlugin, let entry = catalogEntry, let fields = ConnectorKeysSection.fields(entry) {
                    ConnectorKeysSection(name: name, fields: fields, store: store)
                }
                toolsSection(server, state: state)
                if !server.isFromPlugin {
                    Button(role: .destructive) {
                        confirmingRemove = true
                    } label: {
                        Label(AppLocalization.string("Remove Server", table: .bots), systemImage: "trash")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .frame(minHeight: 44)
                    }
                    .disabled(removing)
                    .conduitGlassControl(cornerRadius: 16, tint: .red.opacity(0.12))
                }
            } else {
                Text("This server isn't configured anymore.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            Text("Changes apply to new sessions.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
        }
        // Turned on lands after the host answers, so the actions and tools
        // it reveals animate on the value, page-wide.
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: server?.enabled)
        .navigationTitle(Text(verbatim: name))
        // A kept server is tested once Hermes lists it, as on the tab.
        .task(id: store.showsKept.contains(.connectors) ? nil : name) {
            guard !store.showsKept.contains(.connectors) else { return }
            firstTestAsked = true
            if let server, server.enabled, probe == nil, !store.probing.contains(name) {
                await store.probe(name)
            }
        }
        .onDisappear {
            // Safari covering the page isn't leaving it.
            if browser == nil { cancelSignIn() }
        }
        .onChange(of: appState.activeDashboardID) { _, _ in
            editing = false
            confirmingRemove = false
            cancelSignIn()
        }
        .onChange(of: appState.currentCapabilitiesOwner) { _, _ in cancelSignIn() }
        .onChange(of: appState.client.map { ObjectIdentifier($0) }) { _, _ in cancelSignIn() }
        .onChange(of: name) { _, _ in cancelSignIn() }
        .onChange(of: store.generation) { _, _ in cancelSignIn() }
        .onChange(of: server) { _, _ in cancelSignIn() }
        .fullScreenCover(item: $browser, onDismiss: {
            cancelSignIn()
            browserClosing = false
        }) { page in
            BotMcpBrowserView(url: page.url, onDone: { cancelSignIn() })
                .ignoresSafeArea()
        }
        .sheet(isPresented: $editing) {
            ConnectorEditSheet(
                name: name,
                auth: server?.auth,
                profileName: appState.profileDisplayName(store.profile),
                store: store
            ) { saved in
                name = saved
                message = AppLocalization.string("Saved. Changes apply to new sessions.", table: .bots)
            }
        }
        .confirmationDialog(
            Text("Remove \(name)?"),
            isPresented: $confirmingRemove,
            titleVisibility: .visible
        ) {
            Button(AppLocalization.string("Remove"), role: .destructive) { remove() }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: {
            Text("The server leaves this profile's config on your host. Its keys stay in .env.")
        }
    }

    private func header(_ server: ConnectorServer, state: ConnectorState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: server.name)
                .scaledFont(.title3.weight(.semibold))
            Text(verbatim: ConnectorStyle.kind(server, inCatalog: catalogEntry != nil))
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
            if let description = catalogEntry?.description, !description.isEmpty {
                Text(verbatim: description)
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let word = ConnectorStyle.word(state) {
                HStack(spacing: 6) {
                    if let dot = ConnectorStyle.dot(state) {
                        Circle().fill(dot).frame(width: 7, height: 7).accessibilityHidden(true)
                    }
                    Text(verbatim: word)
                        .scaledFont(.subheadline.weight(.semibold))
                }
            }
            if case .failed(let error) = state, !error.isEmpty {
                Text(verbatim: error)
                    .scaledFont(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if let plugin = server.plugin {
                Text(verbatim: plugin.isEmpty
                    ? AppLocalization.string("A plugin provides this server. Change it from Plugins.", table: .bots)
                    : AppLocalization.string("The \(plugin) plugin provides this server. Change it from Plugins.", table: .bots))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Toggle(isOn: Binding(
                    get: { server.enabled },
                    set: { enabled in
                        message = nil
                        Task {
                            do {
                                try await store.setServerEnabled(server.name, enabled: enabled)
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
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .settingsCard()
    }

    @ViewBuilder
    private func actions(_ server: ConnectorServer, state: ConnectorState) -> some View {
        Button {
            Haptics.selection()
            message = nil
            // Tested on the profile showing when it was pressed, or not at all.
            let generation = store.generation
            Task { await store.probe(server.name, generation: generation) }
        } label: {
            Label(
                state == .checking ? AppLocalization.string("Testing…", table: .bots) : AppLocalization.string("Test Connection"),
                systemImage: "arrow.clockwise"
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .frame(minHeight: 44)
        }
        .disabled(state == .checking)
        .conduitGlassControl(cornerRadius: 16, tint: .conduitAura.opacity(0.12))
        if server.canSignIn, state == .needsSignIn || server.auth == "oauth" {
            if signInID != nil {
                Button {
                    cancelSignIn()
                } label: {
                    Label(AppLocalization.string("Stop Waiting", table: .bots), systemImage: "xmark.circle")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .frame(minHeight: 44)
                }
                .conduitGlassControl(cornerRadius: 16, tint: .orange.opacity(0.12))
            } else {
                Button {
                    signIn()
                } label: {
                    Label(AppLocalization.string("Sign In"), systemImage: "person.badge.key")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .frame(minHeight: 44)
                }
                .disabled(browserClosing || !appState.isConnected || store.showsKept.contains(.connectors))
                .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.14))
            }
        }
    }

    @ViewBuilder
    private func toolsSection(_ server: ConnectorServer, state: ConnectorState) -> some View {
        ConduitSettingsSection(title: AppLocalization.string("Tools"), symbol: "wrench.and.screwdriver", tint: .conduitAccent) {
            if !server.enabled {
                Text(verbatim: AppLocalization.string("\(server.name) is off. Turn it on to read the tools it brings.", table: .bots))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            } else if state == .checking || (probe == nil && state == .unknown && !firstTestAsked && !keptListFailed) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading the tool list…")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if let probe, probe.ok {
                if probe.tools.isEmpty {
                    Text("This server brings no tools.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(probe.tools) { tool in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: tool.name)
                                .scaledFont(.caption.monospaced().weight(.semibold))
                            if !tool.description.isEmpty {
                                Text(verbatim: tool.description)
                                    .scaledFont(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else if probe == nil && state == .unknown {
                // A test cut off under it recorded nothing.
                Text("Not tested yet. Test Connection reads its tools.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            } else if state == .needsSignIn {
                Text(verbatim: AppLocalization.string("Sign in to \(server.name) to read its tools.", table: .bots))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Text("Tool list unavailable.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Same phone-owned callback as Edit Bot, never the dashboard callback.
    private func signIn() {
        guard signInID == nil, !browserClosing, let client = appState.client, appState.isConnected,
              store.serves(appState.currentCapabilitiesOwner),
              !store.showsKept.contains(.connectors) else { return }
        let owner = appState.currentCapabilitiesOwner
        let runtimeOwner = appState.currentDashboardRuntimeOwner()
        let generation = store.generation
        let profile = store.profile
        let name = self.name
        let id = UUID()
        signInID = id
        Haptics.selection()
        message = nil
        signInTask = Task {
            let outcome = await NativeMCPSignIn.run(
                profile: profile, name: name,
                rpc: { try await client.botMcpOAuth($0, params: $1) },
                isCurrent: {
                    signInID == id && store.generation == generation && store.serves(owner)
                        && appState.currentCapabilitiesOwner == owner && appState.client === client
                },
                open: { browser = BotMcpBrowserPage(url: $0) }
            )
            // A sign-in Hermes took is kept for the MCP page while Conduit is
            // on the same Hermes, even if this page moved on meanwhile.
            if outcome == .signedIn, let runtimeOwner, appState.ownsDashboardRuntime(runtimeOwner), appState.client === client {
                appState.keepMcpSignedIn(profile: profile, name: name, on: runtimeOwner)
            }
            // An old task must not close a newer browser or clear its wait.
            guard signInID == id, !Task.isCancelled,
                  store.generation == generation, store.serves(owner),
                  appState.currentCapabilitiesOwner == owner, appState.client === client else { return }
            signInID = nil
            signInTask = nil
            browserClosing = browser != nil
            browser = nil
            switch outcome {
            case .signedIn:
                message = AppLocalization.string("Signed in.", table: .bots)
                Haptics.success()
                await store.probe(name)
            case .cancelled: break
            case .failed(let problem): message = problem
            }
        }
    }

    private func cancelSignIn() {
        signInTask?.cancel()
        signInTask = nil
        if signInID != nil { message = nil }
        signInID = nil
        if browser != nil { browserClosing = true }
        browser = nil
    }

    private func remove() {
        cancelSignIn()
        removing = true
        Task {
            do {
                try await store.removeServer(name)
                Haptics.success()
                removing = false
                dismiss()
            } catch {
                message = UserFacingError.message(for: error)
                removing = false
            }
        }
    }
}

/// Install a catalog server: what it runs, and the keys it asks for. Takes
/// plain values (no AppState) as a sheet should.
struct ConnectorInstallSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    let entry: ConnectorCatalogEntry
    let install: ([String: String]) -> Void
    @State private var values: [String: String] = [:]

    private var canInstall: Bool {
        entry.requiredEnv.filter(\.required).allSatisfy {
            !(values[$0.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        NavigationStack {
            // Settings' own page (Eric 2026-11-05).
            SettingsDetailContainer {
                if !entry.description.isEmpty {
                    Text(verbatim: entry.description)
                        .scaledFont(.subheadline)
                        .padding(.horizontal, 16)
                }
                ConduitSettingsSection(title: AppLocalization.string("Runs", table: .bots), symbol: "terminal", tint: .orange) {
                    if let url = entry.url {
                        Text(verbatim: url)
                            .scaledFont(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    if let command = entry.command {
                        Text(verbatim: ([command] + entry.args).joined(separator: " "))
                            .scaledFont(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    Text("Check what it runs before you install it.")
                        .settingsCaption()
                }
                ConduitSettingsSection(title: AppLocalization.string("Keys", table: .bots), symbol: "key", tint: .conduitAccent) {
                    ForEach(entry.requiredEnv) { field in
                        SecureField(
                            field.required ? field.prompt : AppLocalization.string("\(field.prompt) (optional)", table: .bots),
                            text: Binding(
                                get: { values[field.name] ?? "" },
                                set: { values[field.name] = $0 }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }
                    Text("Saved to this profile on your host. Conduit never reads them back.")
                        .settingsCaption()
                }
            }
            .navigationTitle(Text(verbatim: entry.name))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Install")) {
                        let filled = values.compactMapValues { value -> String? in
                            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                            return trimmed.isEmpty ? nil : trimmed
                        }
                        install(filled)
                        dismiss()
                    }
                    .disabled(!canInstall)
                }
            }
        }
    }
}

/// Edit a server's entry in the profile's config (#1570): its name, address
/// or command in a form, or the whole entry as JSON, as Hermes Desktop's
/// mcp.json editor shows it. Takes plain values (no AppState) as a sheet
/// should.
struct ConnectorEditSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    let name: String
    let auth: String?
    let profileName: String
    let store: CapabilitiesStore
    let onSaved: (String) -> Void
    @State private var edit: ConnectorServerEdit?
    /// The profile and dashboard the entry was read from, by the store's
    /// generation: a save after a switch writes nothing.
    @State private var openedOn: Int?
    @State private var loadError: String?
    @State private var showingJSON = false
    @State private var problem: String?
    @State private var saving = false

    /// The form's entry, never a `Binding($edit)` unwrap, which traps if a
    /// field's UIKit view reads it once more after `edit` is nil (as the
    /// document editor did, builds 301-306).
    private var editBinding: Binding<ConnectorServerEdit> {
        Binding(get: { edit ?? .newServer() }, set: { if edit != nil { edit = $0 } })
    }

    var body: some View {
        NavigationStack {
            SettingsDetailContainer {
                if let loadError {
                    SettingsCard {
                        Text(verbatim: loadError)
                            .scaledFont(.footnote)
                            .foregroundStyle(.red)
                        Button("Try Again") {
                            self.loadError = nil
                            Task { await load() }
                        }
                        .buttonStyle(.settings)
                    }
                } else if edit != nil {
                    ConnectorEntryForm(
                        edit: editBinding,
                        showingJSON: $showingJSON,
                        problem: $problem,
                        auth: auth,
                        profileName: profileName
                    )
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading the server's settings…")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                }
            }
            .navigationTitle(Text("Edit Server"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // A save on its way finishes here, so what Hermes says
                    // about it is shown.
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(AppLocalization.string("Save")) { save() }
                            .disabled(edit == nil)
                    }
                }
            }
            .interactiveDismissDisabled(saving)
            .task { await load() }
        }
    }

    private func load() async {
        guard edit == nil else { return }
        do {
            let generation = store.generation
            edit = ConnectorServerEdit(name: name, entry: try await store.serverConfig(name))
            openedOn = generation
        } catch {
            loadError = UserFacingError.message(for: error)
        }
    }

    private func save() {
        guard let edit, let openedOn else { return }
        problem = nil
        let saved: (name: String, entry: [String: Any])
        do {
            saved = try edit.saved(fromJSON: showingJSON)
        } catch {
            problem = UserFacingError.message(for: error)
            return
        }
        saving = true
        Task {
            do {
                try await store.saveServer(
                    original: edit.originalName,
                    loaded: edit.loaded,
                    name: saved.name,
                    entry: saved.entry,
                    openedOn: openedOn
                )
                Haptics.success()
                onSaved(saved.name)
                dismiss()
            } catch {
                problem = UserFacingError.message(for: error)
                saving = false
            }
        }
    }
}

/// Add Server: an MCP server typed in rather than taken from Hermes'
/// catalog, on the Connectors tab and Edit Bot's MCP page, with Edit
/// Server's form and JSON. `add` has Hermes write it (`mcp.servers.add`)
/// and throws what Hermes refused, which the sheet shows, staying open.
/// Takes plain values (no AppState) as a sheet should.
struct ConnectorAddSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    let profileName: String
    let add: @MainActor (_ name: String, _ entry: [String: Any], _ bearerToken: String?) async throws -> Void
    let onAdded: (String) -> Void
    @State private var edit = ConnectorServerEdit.newServer()
    @State private var showingJSON = false
    @State private var problem: String?
    @State private var saving = false

    var body: some View {
        NavigationStack {
            SettingsDetailContainer {
                ConnectorEntryForm(
                    edit: $edit,
                    showingJSON: $showingJSON,
                    problem: $problem,
                    auth: nil,
                    profileName: profileName
                )
            }
            .navigationTitle(Text(verbatim: AppLocalization.string("Add MCP Server", table: .bots)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(AppLocalization.string("Add")) { save() }
                    }
                }
            }
            .interactiveDismissDisabled(saving)
        }
    }

    private func save() {
        problem = nil
        let added: (name: String, entry: [String: Any], bearerToken: String?)
        do {
            added = try edit.added(fromJSON: showingJSON)
        } catch {
            problem = UserFacingError.message(for: error)
            return
        }
        saving = true
        Task {
            do {
                try await add(added.name, added.entry, added.bearerToken)
                Haptics.success()
                onAdded(added.name)
                dismiss()
            } catch {
                problem = UserFacingError.message(for: error)
                saving = false
            }
        }
    }
}

/// Edit Server's and Add Server's fields: the name, then the address or
/// the command and its arguments, or the whole entry as JSON. A new
/// server's form also chooses how it's reached and how it signs in.
struct ConnectorEntryForm: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Binding var edit: ConnectorServerEdit
    @Binding var showingJSON: Bool
    @Binding var problem: String?
    /// How the server being edited signs in now; nil for a new one.
    let auth: String?
    let profileName: String

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Name"), symbol: "server.rack", tint: .conduitAccent) {
            Picker(selection: Binding(
                get: { showingJSON },
                set: { toJSON in switchView(toJSON: toJSON) }
            )) {
                Text("Settings").tag(false)
                Text(verbatim: "JSON").tag(true)
            } label: {
                EmptyView()
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel(Text("Edit as"))
            TextField(AppLocalization.string("Name"), text: $edit.name)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Text(verbatim: AppLocalization.string("Saved to \(profileName)'s config on your host. Changes apply to new sessions.", table: .bots))
                .settingsCaption()
            if edit.renameSignsOut(auth: auth) {
                Text("A new name signs it out. Sign in again after saving.")
                    .settingsCaption()
            }
        }
        if showingJSON {
            ConduitSettingsSection(title: SettingsNames.json, symbol: "curlybraces", tint: .purple) {
                TextEditor(text: $edit.json)
                    .scaledFont(.footnote.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(minHeight: 240)
                    .settingsEditorBox()
                    .accessibilityLabel(Text(verbatim: "JSON"))
                Button(AppLocalization.string("Format", table: .bots)) {
                    do {
                        try edit.formatJSON()
                        problem = nil
                    } catch {
                        problem = UserFacingError.message(for: error)
                    }
                }
                .buttonStyle(.settings)
                if edit.isNew {
                    Text("Headers here are saved in the config as written. For a token Hermes keeps in .env, use Settings.")
                        .settingsCaption()
                } else {
                    Text("Keys Hermes saved for this server stay in .env on your host. The JSON shows only their names.")
                        .settingsCaption()
                }
            }
        } else {
            if edit.isNew {
                ConduitSettingsSection(title: AppLocalization.string("Runs", table: .bots), symbol: "point.3.connected.trianglepath.dotted", tint: .conduitAura) {
                    Picker(selection: Binding(
                        get: { edit.isRemote },
                        set: { edit.setReachedByAddress($0) }
                    )) {
                        Text("Address").tag(true)
                        Text("Command").tag(false)
                    } label: {
                        EmptyView()
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel(Text("Reached by"))
                    if edit.isRemote {
                        Text("A server online, reached by its address (HTTP or SSE).")
                            .settingsCaption()
                    } else {
                        Text("A program Hermes starts on your host (stdio).")
                            .settingsCaption()
                    }
                }
            }
            if edit.isRemote {
                ConduitSettingsSection(title: AppLocalization.string("Address"), symbol: "link", tint: .blue) {
                    TextField(AppLocalization.string("Address"), text: $edit.url, prompt: edit.isNew ? Text(verbatim: "https://example.com/mcp") : nil)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !edit.isNew {
                        Text("Headers, keys and the rest stay as they are. Change them in JSON.")
                            .settingsCaption()
                    }
                }
                if edit.isNew {
                    signInSection
                }
            } else {
                ConduitSettingsSection(title: AppLocalization.string("Command"), symbol: "terminal", tint: .orange) {
                    TextField(AppLocalization.string("Command"), text: $edit.command, prompt: edit.isNew ? Text(verbatim: "npx") : nil)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                ConduitSettingsSection(title: AppLocalization.string("Arguments"), symbol: "list.bullet", tint: .orange) {
                    TextEditor(text: $edit.arguments)
                        .scaledFont(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(minHeight: 88)
                        .settingsEditorBox()
                        .accessibilityLabel(Text("Arguments"))
                    if edit.isNew {
                        Text("One per line. Add env and the rest in JSON.")
                            .settingsCaption()
                    } else {
                        Text("One per line. Keys, env and the rest stay as they are. Change them in JSON.")
                            .settingsCaption()
                    }
                }
            }
        }
        if let problem {
            Text(verbatim: problem)
                .scaledFont(.footnote)
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .padding(.horizontal, 16)
        }
    }

    /// How a new server reached by address signs in: not at all, with a
    /// bearer token Hermes keeps in .env, or with OAuth from its page.
    private var signInSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Sign-in", table: .bots), symbol: "key", tint: .conduitAccent) {
            Picker(selection: $edit.signIn) {
                Text("None").tag(ConnectorServerEdit.SignIn.none)
                Text("Token").tag(ConnectorServerEdit.SignIn.token)
                Text(verbatim: "OAuth").tag(ConnectorServerEdit.SignIn.oauth)
            } label: {
                EmptyView()
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel(Text(AppLocalization.string("Sign-in", table: .bots)))
            switch edit.signIn {
            case .none:
                EmptyView()
            case .token:
                SecureField(AppLocalization.string("Token"), text: $edit.token)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Text("Sent as a bearer token. Hermes keeps it in .env on your host; it isn't shown again.")
                    .settingsCaption()
            case .oauth:
                Text("Sign in from the server's page once it's added.")
                    .settingsCaption()
            }
        }
    }

    /// The form and the JSON show the same entry; a JSON that doesn't parse
    /// keeps the JSON open with what's wrong.
    private func switchView(toJSON: Bool) {
        guard toJSON != showingJSON else { return }
        var next = edit
        do {
            if toJSON { try next.showJSON() } else { try next.showForm() }
            edit = next
            showingJSON = toJSON
            problem = nil
        } catch {
            problem = UserFacingError.message(for: error)
        }
    }
}
