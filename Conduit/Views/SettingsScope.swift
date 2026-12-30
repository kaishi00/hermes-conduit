import SwiftUI

/// What a setting affects and where it's kept (issue 5553;
/// docs/FEATURE_MAP.md, Settings scope): said under a page's title, on a card
/// or a row that differs from its page, and on a Settings search result.
enum SettingsScope: Hashable {
    /// The profile in use, kept on Hermes: every device shows the same.
    case profile
    /// Every profile, kept on Hermes.
    case host
    /// This device, whichever profile is in use.
    case device
    /// This device, or every device while Sync across devices is on and the
    /// Hermes in use keeps it.
    case synced
    /// The profile in use, on this device.
    case profileOnDevice
    /// The profile in use, on this device, or on every device while Sync
    /// across devices is on.
    case profileSynced

    /// What it comes to now: with sync off, a synced preference is this
    /// device's own.
    func resolved(syncs: Bool) -> SettingsScope {
        guard !syncs else { return self }
        switch self {
        case .synced: return .device
        case .profileSynced: return .profileOnDevice
        default: return self
        }
    }

    var symbol: String {
        switch self {
        case .profile, .profileOnDevice, .profileSynced: return "person.crop.circle"
        case .host: return "server.rack"
        case .device: return "iphone"
        case .synced: return "arrow.triangle.2.circlepath"
        }
    }

    func label(profileName: String) -> String {
        switch self {
        case .profile: return AppLocalization.string("This profile · \(profileName)", table: .settings)
        case .host: return AppLocalization.string("Every profile on this Hermes", table: .settings)
        case .device: return AppLocalization.string("This device only")
        case .synced: return AppLocalization.string("Synced across devices", table: .settings)
        case .profileOnDevice: return AppLocalization.string("This profile, on this device only · \(profileName)", table: .settings)
        case .profileSynced: return AppLocalization.string("This profile, synced across devices · \(profileName)", table: .settings)
        }
    }

    /// Where it's kept, and what switching profiles does to it.
    var detail: String {
        switch self {
        case .profile: return AppLocalization.string("Kept on your Hermes, so it's the same on all your devices. Each profile has its own.", table: .settings)
        case .host: return AppLocalization.string("Kept on your Hermes. It stays the same when you switch profiles.", table: .settings)
        case .device: return AppLocalization.string("Kept on this device. It stays the same when you switch profiles.", table: .settings)
        case .synced: return AppLocalization.string("Shared with your other devices by Sync across devices.", table: .settings)
        case .profileOnDevice: return AppLocalization.string("Kept on this device. Each profile has its own.", table: .settings)
        case .profileSynced: return AppLocalization.string("Shared with your other devices by Sync across devices. Each profile has its own.", table: .settings)
        }
    }
}

/// A Settings page's scope, and the cards and rows on it that differ. Cards
/// and rows are named by their key in SettingsSearchIndex.swift;
/// scripts/tests/test_settings_scope.py fails on one the page doesn't draw,
/// on a page with none, and on a row that doesn't say its own.
struct SettingsPageScope {
    let page: SettingsScope
    var cards: [String: SettingsScope] = [:]
    /// By card, then row.
    var rows: [String: [String: SettingsScope]] = [:]
    /// Something on the page says a scope of its own at run time
    /// (SettingsScopeLine).
    var isMixed = false
    /// Cards and rows whose scope what's picked, or the host, moves: they
    /// say it on the page, and a search result, which can't know, says none.
    var varies: Set<String> = []

    /// Nil for a page that sets nothing (Usage, Help & privacy).
    static func of(_ page: SettingsDestination) -> SettingsPageScope? {
        switch page {
        case .profile:
            // Its name may be this device's.
            return SettingsPageScope(page: .profile, isMixed: true)
        case .model, .workspace, .advanced, .capabilities, .credentialVault:
            return SettingsPageScope(page: .profile)
        case .memory:
            return SettingsPageScope(page: .profile, cards: ["Pause delegation": .host])
        case .chat:
            // Its Hermes settings are config fields, always the profile's.
            return SettingsPageScope(page: .device, cards: [
                "During a response": .profile,
                "Chat text size": .synced,
                "Chat text style": .synced,
                "Long replies": .synced,
                "Keyboard": .synced,
                "Chats open on your computer": .synced,
                "Haptic feedback": .synced,
            ])
        case .voice:
            return SettingsPageScope(page: .profileSynced, cards: [
                "Set up voice": .profileOnDevice,
                "Calls": .synced,
                "Read Aloud": .synced,
                "API key": .profile,
                "Unsaved voice calls": .device,
                "Microphone and output": .device,
                "Hermes and your settings": .device,
                "Dictation": .synced,
                "Wake phrase": .profileOnDevice,
            ], rows: [
                "Classic": ["Listens with": .profile, "Speaks with": .profile],
                "Calls": ["Talk over Hermes on the speaker": .profileSynced],
                "Read Aloud": ["Speaking voice": .profile],
                "Dictation": ["Custom words": .host, "Corrections": .host],
                "Wake phrase": ["Listen on CarPlay": .device, "Listen while other audio plays": .device],
                "GPT-Live": [
                    "Billing": .profileOnDevice,
                    "Time limit per call": .profileOnDevice,
                    "Calls from Hermes on the API key": .profileOnDevice,
                    "Calls from Hermes on Nous credits": .profileOnDevice,
                ],
            ], varies: ["Listens with", "Speaks with", "Speaking voice", "Custom words", "Corrections"])
        case .hermesCalls:
            return SettingsPageScope(page: .profile, rows: ["Calls from Hermes": [
                "Ring like a phone call": .device,
                "Ringtone": .device,
                "Answer automatically": .profileOnDevice,
                "Start on the speaker": .device,
            ]])
        case .carPlayWatch:
            return SettingsPageScope(page: .device, cards: ["CarPlay": .synced])
        case .people:
            return SettingsPageScope(page: .host, cards: ["This Hermes": .profile, "Shared with you": .device])
        case .pulse:
            return SettingsPageScope(page: .host, cards: ["Do it": .device])
        case .botDirectory:
            return SettingsPageScope(page: .host)
        case .conduitPlugin:
            return SettingsPageScope(page: .host, isMixed: true, varies: ["Update notices"])
        case .gateway:
            return SettingsPageScope(page: .device, cards: ["Hermes": .host])
        case .location:
            return SettingsPageScope(page: .device, cards: ["History on the host": .profile, "Place rules": .profile],
                                     varies: ["History on the host", "Place rules"])
        case .appearance:
            return SettingsPageScope(page: .device, cards: [
                "Accent color": .synced,
                "Tabs": .synced,
                "Main button": .synced,
                "Sessions bar": .synced,
                "Chat voice button": .synced,
                "Project chats": .synced,
                "Group Chats": .synced,
            ], isMixed: true)
        case .notifications:
            return SettingsPageScope(page: .device, cards: [
                "Lock Screen": .synced,
                "Replies to messages from": .profile,
                "Connect a Hermes profile": .profileOnDevice,
                "Verify pairing": .profileOnDevice,
            ], rows: ["Lock Screen": ["Messages from your computer": .device]])
        case .shortcutInbox:
            // What's logged is on the profile's Hermes.
            return SettingsPageScope(page: .profile, cards: ["Junk": .device])
        case .savedDashboards:
            // The addresses reach the other devices; everything else stays.
            return SettingsPageScope(page: .device, isMixed: true, varies: ["Saved Dashboards"])
        case .syncedPreferences, .health, .phone:
            return SettingsPageScope(page: .device)
        case .usage, .screenQuestion, .about, .conduitDesktop:
            return nil
        }
    }
}

/// A page's scopes as it shows them: with the profile's name, sync on or
/// off, and its cards by the titles they're drawn with.
struct SettingsScopes: Equatable {
    let page: SettingsScope
    /// Whether everything on the page has the page's scope.
    let isUniform: Bool
    private let syncs: Bool
    private var profileName: String
    private let cards: [String: SettingsScope]
    private let rows: [String: [String: SettingsScope]]
    private let varies: Set<String>

    init?(_ destination: SettingsDestination, profileName: String, syncs: Bool) {
        guard let scope = SettingsPageScope.of(destination) else { return nil }
        self.profileName = profileName
        self.syncs = syncs
        let page = scope.page.resolved(syncs: syncs)
        self.page = page
        let rows = scope.rows.mapValues { $0.mapValues { $0.resolved(syncs: syncs) } }
        self.rows = rows
        varies = scope.varies
        var titled: [String: SettingsScope] = [:]
        for (key, value) in scope.cards {
            let resolved = value.resolved(syncs: syncs)
            titled[key] = resolved
            for card in SettingsSearch.cards where card.page == destination && card.title.key == key {
                titled[card.title.text] = resolved
            }
        }
        cards = titled
        isUniform = !scope.isMixed && titled.values.allSatisfy { $0 == page }
            && rows.values.allSatisfy { $0.values.allSatisfy { $0 == page } }
    }

    /// The same scopes naming another profile: a card kept with a profile
    /// that may not be the one in use.
    func naming(_ profileName: String) -> SettingsScopes {
        var copy = self
        copy.profileName = profileName
        return copy
    }

    /// A scope only known at run time, when it isn't the page's.
    func own(_ scope: SettingsScope) -> SettingsScope? {
        let resolved = scope.resolved(syncs: syncs)
        return resolved == page ? nil : resolved
    }

    func label(_ scope: SettingsScope) -> String { scope.label(profileName: profileName) }

    /// A card's scope when it isn't the page's.
    func card(_ title: String?) -> SettingsScope? {
        guard let title, let scope = cards[title], scope != page else { return nil }
        return scope
    }

    /// A row's scope when it isn't its card's: `picked` where what's picked
    /// moves it, else the one the page's map gives.
    func row(_ row: String, in card: String, as picked: SettingsScope? = nil) -> SettingsScope? {
        guard let scope = picked?.resolved(syncs: syncs) ?? rows[card]?[row], scope != cards[card] ?? page else { return nil }
        return scope
    }

    /// What a search result says: the row's scope, or its card's, or the
    /// one of the card it's inside, or the page's; none where it varies.
    func result(row: String? = nil, card: String, within: [String]) -> String? {
        guard varies.isDisjoint(with: [card] + [row].compactMap { $0 }) else { return nil }
        if let row, let scope = rows[card]?[row] { return label(scope) }
        let around: [String] = [card] + within.reversed()
        return label(around.compactMap { cards[$0] }.first ?? page)
    }
}

private struct SettingsScopesKey: EnvironmentKey {
    static let defaultValue: SettingsScopes? = nil
}

extension EnvironmentValues {
    /// Set on the pages Settings home opens; nil elsewhere, where the same
    /// cards say nothing.
    var settingsScopes: SettingsScopes? {
        get { self[SettingsScopesKey.self] }
        set { self[SettingsScopesKey.self] = newValue }
    }
}

/// A scope in a line: a symbol and who the setting is for.
struct SettingsScopeLabel: View {
    let scope: SettingsScope
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: scope.symbol)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .scaledFont(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }
}

/// The top of a Settings page: who its settings are for and where they're
/// kept.
struct SettingsPageScopeLine: View {
    @Environment(\.settingsScopes) private var scopes

    var body: some View {
        if let scopes {
            VStack(alignment: .leading, spacing: 3) {
                SettingsScopeLabel(scope: scopes.page, text: scopes.label(scopes.page))
                Text(verbatim: scopes.isUniform
                     ? scopes.page.detail
                     : scopes.page.detail + " " + AppLocalization.string("Settings that differ say so.", table: .settings))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.scope")
        }
    }
}

/// Under a card's title, when the card isn't for what its page is.
struct SettingsCardScopeLine: View {
    let title: String?
    @Environment(\.settingsScopes) private var scopes

    var body: some View {
        if let scopes, let scope = scopes.card(title) {
            SettingsScopeLabel(scope: scope, text: scopes.label(scope))
                .padding(.horizontal, 16)
        }
    }
}

/// Under a row, when the row isn't for what its card is. Both by the keys
/// SettingsPageScope names them with.
struct SettingsRowScopeLine: View {
    let row: String
    let card: String
    let picked: SettingsScope?
    @Environment(\.settingsScopes) private var scopes

    init(_ row: String, in card: String, as picked: SettingsScope? = nil) {
        self.row = row
        self.card = card
        self.picked = picked
    }

    var body: some View {
        if let scopes, let scope = scopes.row(row, in: card, as: picked) {
            SettingsScopeLabel(scope: scope, text: scopes.label(scope))
        }
    }
}

/// Beside a setting whose scope is only known at run time, or that shares
/// its card with others: said when it isn't the page's. Its page is `isMixed`.
struct SettingsScopeLine: View {
    let scope: SettingsScope
    @Environment(\.settingsScopes) private var scopes

    init(_ scope: SettingsScope) { self.scope = scope }

    var body: some View {
        if let scopes, let own = scopes.own(scope) {
            SettingsScopeLabel(scope: own, text: scopes.label(own))
        }
    }
}
