//
//  PluginCatalogViews.swift
//  Conduit
//
//  Settings > Skills & tools > Plugins' catalog, as Hermes Desktop's plugin
//  catalog browses it: a shelf of featured plugins with their pictures,
//  Browse All with the catalog's tiers (official, verified, community),
//  categories and a search, and a plugin's page with its pictures, what it
//  adds, the keys it needs, its known issues, its links and Install. All
//  from Hermes' `/api/dashboard/plugins/catalog`; pictures come only from
//  GitHub's hosts, as Hermes' catalog allows.
//

import SwiftUI

enum PluginCatalogStyle {
    static func tierPill(_ entry: PluginCatalogEntry) -> CapabilityPillModel {
        tierPill(tier: entry.normalizedTier)
    }

    static func tierPill(tier: String) -> CapabilityPillModel {
        switch tier {
        case "official": return CapabilityPillModel(text: AppLocalization.string("Official"), tint: .conduitAura)
        case "verified": return CapabilityPillModel(text: AppLocalization.string("Verified"), tint: .green)
        default: return CapabilityPillModel(text: AppLocalization.string("Community"))
        }
    }

    static func tierTitle(_ tier: String) -> String { tierPill(tier: tier).text }

    /// `software-development` reads as "Software Development".
    static func categoryTitle(_ category: String) -> String {
        category.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

/// A plugin's picture, or its glyph on a tinted ground while there's none.
struct PluginCatalogArtwork: View {
    let url: URL?
    var cornerRadius: CGFloat = 12

    var body: some View {
        // The picture fills an overlay, so its own size never sizes the
        // frame: in a ZStack a wide banner stretched the page past the
        // screen.
        Rectangle()
            .fill(Color.conduitAura.opacity(0.12))
            .overlay {
                if let url {
                    AsyncImage(url: url) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFill()
                        } else {
                            placeholder
                        }
                    }
                } else {
                    placeholder
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityHidden(true)
    }

    private var placeholder: some View {
        Image(systemName: "shippingbox")
            .scaledFont(.title3)
            .foregroundStyle(Color.conduitAura)
    }
}

/// The Plugins tab's catalog: the featured shelf and Browse All.
struct PluginCatalogShelf: View {
    let store: CapabilitiesStore

    var body: some View {
        let featured = CapabilityPluginFilter.featured(store.pluginCatalog)
        CapabilitySection(
            title: AppLocalization.string("Plugin catalog"),
            symbol: "shippingbox",
            tint: .conduitAura,
            footer: AppLocalization.string("Reviewed plugins from Hermes' catalog.", table: .bots)
        ) {
            if !featured.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(featured) { entry in
                            NavigationLink {
                                PluginCatalogDetailPage(name: entry.name, store: store)
                                    .v2TabBarClearance()
                            } label: {
                                PluginFeaturedCard(entry: entry)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 10)
                }
                CapabilityRowDivider()
            }
            NavigationLink {
                PluginCatalogBrowsePage(store: store)
                    .v2TabBarClearance()
            } label: {
                CapabilityRowLabel(
                    symbol: "square.grid.2x2",
                    title: AppLocalization.string("Browse All Plugins", table: .bots),
                    meta: "\(store.pluginCatalog.count)",
                    chevron: true
                )
            }
            .buttonStyle(.plain)
        }
    }
}

private struct PluginFeaturedCard: View {
    let entry: PluginCatalogEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PluginCatalogArtwork(url: entry.imageURL)
                .frame(width: 220, height: 124)
            HStack(spacing: 6) {
                Text(verbatim: entry.displayName)
                    .scaledFont(.subheadline.weight(.semibold))
                    .lineLimit(1)
                CapabilityPill(text: PluginCatalogStyle.tierPill(entry).text, tint: PluginCatalogStyle.tierPill(entry).tint)
            }
            Text(verbatim: entry.description)
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(width: 220, alignment: .leading)
        }
        .frame(width: 220, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct PluginCatalogBrowsePage: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let store: CapabilitiesStore
    @State private var query = ""
    @State private var tier: String?
    @State private var category: String?
    /// The list, its tiers and categories, worked out again only when the
    /// catalog, the search or a filter changes: the store publishes often
    /// (a busy flag, a read), and sorting three thousand entries each time
    /// made the page stutter.
    @State private var memo = CapabilityListMemo<BrowseInput, BrowseRows>()

    private struct BrowseInput: Equatable {
        let catalog: [PluginCatalogEntry]
        let query: String
        let tier: String?
        let category: String?
    }

    private struct BrowseRows {
        let entries: [PluginCatalogEntry]
        let tiers: [String]
        let categories: [String]
    }

    var body: some View {
        let rows = memo.value(for: BrowseInput(catalog: store.pluginCatalog, query: query, tier: tier, category: category)) { input in
            BrowseRows(
                entries: CapabilityPluginFilter.browse(input.catalog, query: input.query, tier: input.tier, category: input.category),
                // A choice a refresh took away stays listed, so it can be cleared.
                tiers: CapabilityPluginFilter.tiers(in: input.catalog, keeping: input.tier),
                categories: CapabilityPluginFilter.categories(in: input.catalog, keeping: input.category)
            )
        }
        let entries = rows.entries
        CapabilityTabScroll(refresh: { await store.loadPlugins() }) {
            filters(tiers: rows.tiers, categories: rows.categories)
            if entries.isEmpty {
                CapabilityEmptyState(
                    title: AppLocalization.string("No matching plugins", table: .bots),
                    symbol: "shippingbox",
                    message: query.isEmpty ? nil : AppLocalization.string("Nothing matches “\(query)”.")
                )
            } else {
                CapabilitySection(
                    title: tier.map(PluginCatalogStyle.tierTitle) ?? AppLocalization.string("All Plugins", table: .bots),
                    symbol: "shippingbox",
                    tint: .conduitAura
                ) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        CapabilityCardRow(divided: index > 0) {
                            NavigationLink {
                                PluginCatalogDetailPage(name: entry.name, store: store)
                                    .v2TabBarClearance()
                            } label: {
                                PluginCatalogListRow(entry: entry)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .navigationTitle(Text("Plugin catalog"))
        .pageSearchable(text: $query, prompt: Text("Search plugins"))
    }

    @ViewBuilder
    private func filters(tiers: [String], categories: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if tiers.count > 1 || tier != nil {
                Picker(selection: $tier) {
                    Text("All").tag(String?.none)
                    ForEach(tiers, id: \.self) { tier in
                        Text(verbatim: PluginCatalogStyle.tierTitle(tier)).tag(String?.some(tier))
                    }
                } label: {
                    Text("Tier")
                }
                .pickerStyle(.segmented)
            }
            if categories.count > 1 || category != nil {
                Menu {
                    Picker(selection: $category) {
                        Text("All Categories").tag(String?.none)
                        ForEach(categories, id: \.self) { category in
                            Text(verbatim: PluginCatalogStyle.categoryTitle(category)).tag(String?.some(category))
                        }
                    } label: {
                        Text("Category")
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .accessibilityHidden(true)
                        Text(verbatim: category.map(PluginCatalogStyle.categoryTitle) ?? AppLocalization.string("All Categories"))
                            .scaledFont(.subheadline.weight(.semibold))
                        Image(systemName: "chevron.down")
                            .scaledFont(.caption2.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(Color.conduitAccent)
                    .padding(.horizontal, 4)
                }
                .accessibilityLabel(Text("Category"))
                .accessibilityValue(Text(verbatim: category.map(PluginCatalogStyle.categoryTitle) ?? AppLocalization.string("All Categories")))
            }
        }
    }
}

private struct PluginCatalogListRow: View {
    let entry: PluginCatalogEntry

    private var pills: [CapabilityPillModel] {
        var pills = [PluginCatalogStyle.tierPill(entry)]
        if entry.installed {
            pills.append(CapabilityPillModel(text: AppLocalization.string("Installed"), tint: .green))
        }
        return pills
    }

    var body: some View {
        HStack(spacing: 11) {
            PluginCatalogArtwork(url: entry.imageURL, cornerRadius: 8)
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: entry.displayName)
                    .scaledFont(.subheadline.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if !entry.category.isEmpty {
                        Text(verbatim: PluginCatalogStyle.categoryTitle(entry.category))
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    ForEach(pills, id: \.self) { pill in
                        CapabilityPill(text: pill.text, tint: pill.tint)
                    }
                }
                if !entry.description.isEmpty {
                    Text(verbatim: entry.description)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.conduitTertiary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
    }
}

/// A catalog plugin's page: its pictures, what it is, what it adds, the
/// keys it needs, its known issues, its links and Install.
struct PluginCatalogDetailPage: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.openURL) private var openURL
    let name: String
    let store: CapabilitiesStore
    @EnvironmentObject private var appState: AppState
    @State private var confirmsInstall = false
    @State private var message: String?
    /// The dashboard the page opened on: an install goes only there, never
    /// to one switched to under it (issue 2016).
    @State private var openedOn: CapabilitySnapshotOwner?

    /// Read from the store, so an install shows at once.
    private var entry: PluginCatalogEntry? { store.pluginCatalog.first { $0.name == name } }

    var body: some View {
        SettingsDetailContainer {
            if let entry {
                header(entry)
                if !entry.screenshotURLs.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(entry.screenshotURLs, id: \.self) { url in
                                PluginCatalogArtwork(url: url)
                                    .frame(width: 260, height: 160)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
                adds(entry)
                if !entry.requiresEnv.isEmpty {
                    ConduitSettingsSection(title: AppLocalization.string("Keys It Needs", table: .bots), symbol: "key", tint: .orange) {
                        ForEach(entry.requiresEnv, id: \.self) { key in
                            Text(verbatim: key)
                                .scaledFont(.caption.monospaced())
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Text("Hermes reads them from the profile's .env once it's installed.")
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if !entry.knownIssues.isEmpty {
                    ConduitSettingsSection(title: AppLocalization.string("Known Issues", table: .bots), symbol: "exclamationmark.triangle", tint: .orange) {
                        ForEach(entry.knownIssues, id: \.self) { issue in
                            Text(verbatim: issue)
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                details(entry)
            } else {
                Text("This plugin is no longer in Hermes' catalog.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
        }
        .navigationTitle(Text(verbatim: entry?.displayName ?? name))
        .onAppear { if openedOn == nil { openedOn = appState.currentCapabilitiesOwner } }
        .confirmationDialog(
            Text("Install \(entry?.displayName ?? name)?"),
            isPresented: $confirmsInstall,
            titleVisibility: .visible
        ) {
            Button(AppLocalization.string("Install")) { install() }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: {
            if let entry {
                Text(verbatim: entry.capabilitySummary.isEmpty ? entry.description : entry.capabilitySummary)
            }
        }
    }

    private func header(_ entry: PluginCatalogEntry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if entry.imageURL != nil {
                PluginCatalogArtwork(url: entry.imageURL)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .frame(maxWidth: .infinity)
            }
            Text(verbatim: entry.displayName)
                .scaledFont(.title3.weight(.semibold))
            if !entry.maintainer.isEmpty {
                Text(verbatim: AppLocalization.string("By \(entry.maintainer)", table: .bots))
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if !entry.description.isEmpty {
                Text(verbatim: entry.description)
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                CapabilityPill(text: PluginCatalogStyle.tierPill(entry).text, tint: PluginCatalogStyle.tierPill(entry).tint)
                if !entry.category.isEmpty {
                    CapabilityPill(text: PluginCatalogStyle.categoryTitle(entry.category))
                }
                if !entry.version.isEmpty {
                    CapabilityPill(text: "v\(entry.version)")
                }
                if entry.updateAvailable {
                    CapabilityPill(text: AppLocalization.string("Update available", table: .bots), tint: .conduitAccent)
                }
            }
            control(entry)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .settingsCard()
    }

    @ViewBuilder
    private func control(_ entry: PluginCatalogEntry) -> some View {
        if entry.installed {
            Label(AppLocalization.string("Installed"), systemImage: "checkmark.circle.fill")
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(.green)
            if entry.updateAvailable {
                Text("Update it from its page under Installed.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            let busy = store.pluginBusy.contains(entry.name)
            Button {
                confirmsInstall = true
            } label: {
                Label(
                    busy ? AppLocalization.string("Installing…", table: .bots) : AppLocalization.string("Install"),
                    systemImage: "arrow.down.circle"
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .frame(minHeight: 44)
            }
            // A page left open across a switch installs nowhere: Install
            // waits for its own dashboard, as install() does.
            .disabled(busy || (openedOn != nil && !onItsHermes(openedOn)))
            .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.14))
        }
        if store.offersPluginRestart {
            PluginRestartCard {
                store.pluginsNeedRestart = false
            }
        }
        if let message {
            Text(verbatim: message)
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func adds(_ entry: PluginCatalogEntry) -> some View {
        let groups: [(String, [String])] = [
            (AppLocalization.string("Tools"), entry.tools),
            (AppLocalization.string("Hooks", table: .bots), entry.hooks),
            (AppLocalization.string("Middleware", table: .bots), entry.middleware)
        ].filter { !$0.1.isEmpty }
        if !groups.isEmpty {
            ConduitSettingsSection(title: AppLocalization.string("What It Adds", table: .bots), symbol: "puzzlepiece.extension", tint: .conduitAccent) {
                ForEach(groups, id: \.0) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: group.0)
                            .scaledFont(.caption.weight(.semibold))
                        CapabilityFlowLayout(spacing: 6) {
                            ForEach(group.1, id: \.self) { item in
                                CapabilityPill(text: item)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    @ViewBuilder
    private func details(_ entry: PluginCatalogEntry) -> some View {
        ConduitSettingsSection(title: AppLocalization.string("Details"), symbol: "list.bullet", tint: .conduitAura) {
            if !entry.platforms.isEmpty {
                SettingsMetricRow(label: AppLocalization.string("Platforms", table: .bots), value: entry.platforms.joined(separator: ", "), lineLimit: 2)
            }
            SettingsMetricRow(label: AppLocalization.string("Catalog name", table: .bots), value: entry.name, lineLimit: 2)
            if let url = entry.docsURL {
                Button {
                    openURL(url)
                } label: {
                    Label(AppLocalization.string("Documentation", table: .bots), systemImage: "book")
                        .scaledFont(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .tint(.conduitAccent)
            }
            if let url = entry.repoURL {
                Button {
                    openURL(url)
                } label: {
                    Label(AppLocalization.string("View Source", table: .bots), systemImage: "arrow.up.right.square")
                        .scaledFont(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .tint(.conduitAccent)
            }
        }
    }

    /// The page's dashboard is the current one and the store reads it. The
    /// profile is read live (#2018), and a reconnect's new bridge is the
    /// same Hermes.
    private func onItsHermes(_ owner: CapabilitySnapshotOwner?) -> Bool {
        let current = appState.currentCapabilitiesOwner
        guard let owner else { return false }
        return owner.dashboardID == current.dashboardID && store.serves(current)
    }

    /// An install's outcome is said only on the dashboard and profile it
    /// went to.
    private func stillOn(_ owner: CapabilitySnapshotOwner) -> Bool {
        let current = appState.currentCapabilitiesOwner
        return owner.dashboardID == current.dashboardID && owner.profile == current.profile && store.serves(current)
    }

    private func install() {
        let owner = appState.currentCapabilitiesOwner
        guard let entry, onItsHermes(openedOn) else { return }
        Haptics.selection()
        message = nil
        Task {
            do {
                let outcome = try await store.installPlugin(entry)
                // Said only on the page's own dashboard and profile.
                guard stillOn(owner) else { return }
                if !outcome.missingEnv.isEmpty {
                    message = AppLocalization.string("\(outcome.name) is installed but needs a key before it works: \(outcome.missingEnv.joined(separator: ", ")).", table: .bots)
                } else if outcome.restartRequired {
                    message = AppLocalization.string("\(outcome.name) is installed. Restart the gateway to load it.", table: .bots)
                } else {
                    Haptics.success()
                    message = AppLocalization.string("\(outcome.name) is installed and loaded.", table: .bots)
                }
            } catch {
                guard stillOn(owner) else { return }
                message = UserFacingError.message(for: error)
            }
        }
    }
}
