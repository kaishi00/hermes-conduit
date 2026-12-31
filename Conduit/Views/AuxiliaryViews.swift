//
//  AuxiliaryViews.swift
//  Conduit
//
//  Context and settings surfaces.
//

import SwiftUI

private enum ConduitAppVersion {
    static var display: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? AppLocalization.string("Unknown")
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? AppLocalization.string("Unknown")
        return "\(version) (\(build))"
    }
}
import UIKit

// MARK: - Context Sheet

/// The prompt cache's state in the Context sheet, after Hermes' status bar
/// (hermes-agent#161103): live with its time left and when it goes cold, or
/// cold. Nothing while Hermes doesn't know the window, as on a host older
/// than the feature. Judged on this phone's clock, so it turns cold on time.
/// The prompt cache's state as a pill under the window's numbers in the
/// Context sheet (desktop issue 1158, from its layout B): live with the time
/// left and when it goes cold, or cold; nothing while it's unknown.
struct PromptCachePill: View {
    let warmUntil: Double?

    var body: some View {
        if let warmUntil {
            TimelineView(.periodic(from: .now, by: 15)) { context in
                let live = PromptCacheState.isLive(warmUntil, now: context.date) ?? false
                HStack(spacing: 6) {
                    Circle()
                        .fill(.foreground)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(verbatim: live
                         ? AppLocalization.string("Prompt cache live · \(PromptCacheState.timeLeft(warmUntil, now: context.date)) left (until \(PromptCacheState.clock(warmUntil)))", table: .settings)
                         : AppLocalization.string("Prompt cache cold", table: .settings))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(live ? Color.conduitAccent : Color.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    live ? Color.conduitAccent.opacity(0.16) : Color.primary.opacity(0.06),
                    in: Capsule()
                )
                .accessibilityElement(children: .combine)
                .accessibilityHint(Text(live
                    ? AppLocalization.string("Your next message reuses the cached prompt, so it costs less and starts faster.", table: .settings)
                    : AppLocalization.string("Your next message processes the whole prompt again.", table: .settings)))
            }
        }
    }
}

struct ContextSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var breakdown: ContextBreakdown?
    @State private var usage: SessionUsageReadout?

    var body: some View {
        NavigationStack {
            // V2: laid out as a settings page, its cards on the profile's
            // glow and fading under the bar; compact to fit the half sheet.
            SettingsDetailContainer(compact: true) {
                // Desktop issue 1158 (layout A, with B's cache pill): how full
                // the window is says itself first, then the bar with its
                // legend under it, Free last.
                ConduitSettingsSection(title: AppLocalization.string("Context"), symbol: "circle.dotted.circle", tint: .conduitAura) {
                    ContextHeadline(
                        percent: Int(appState.chatRuntimeState.contextPercent.rounded()),
                        used: Int(appState.chatRuntimeState.contextUsed),
                        capacity: capacity,
                        // Not on a saved copy of another chat: the cache is the live chat's.
                        warmUntil: appState.promptCacheWarmUntilOnScreen
                    )
                    ContextWindowBar(
                        segments: segments,
                        capacity: Double(capacity),
                        fallbackFraction: appState.chatRuntimeState.contextPercent / 100
                    )
                    .accessibilityElement()
                    .accessibilityLabel(Text("Window usage"))
                    .accessibilityValue(Text("\(String(Int(appState.chatRuntimeState.contextPercent.rounded())))%"))
                    .padding(.top, 2)
                    if !segments.isEmpty {
                        ContextLegend(segments: segments, capacity: capacity, used: Int(appState.chatRuntimeState.contextUsed))
                    }
                }

                compressCard

                // The chat's provider's quota and the others' (issue 3847).
                let plan = appState.planLimitsOnScreen
                if plan.inUse != nil || !plan.others.isEmpty {
                    PlanLimitsSection(inUse: plan.inUse, others: plan.others, showsAllUsage: appState.farChat == nil)
                }

                // The open chat's tokens and cost (issue 2699).
                if appState.activeSessionId != nil {
                    SessionUsageSection(readout: usage)
                }
            }
            .navigationTitle("Context")
        }
        // The open chat's glow: a Bot Chat's is its bot's.
        .environment(\.settingsGlowTint, appState.profileGlowTint(appState.conversationIdentityProfile))
        .task { await loadBreakdown() }
        .task { usage = await appState.loadOpenChatUsage() ?? .failed }
        // Opened to look: a quota older than half a minute is read again.
        .task { await appState.refreshPlanLimits(maxAge: AppState.planLimitsSheetMaxAge) }
    }

    /// The window's size: the live tick's, which the percent beside it
    /// comes from too, or the breakdown's before the first tick.
    private var capacity: Int {
        let live = Int(appState.chatRuntimeState.contextMax)
        return live > 0 ? live : breakdown?.contextMax ?? 0
    }

    /// Compress Now: the chat's `/compress`, from where its fullness shows.
    /// It runs exactly as the typed command does, and the chat shows its
    /// progress and result; the sheet closes so they're in view.
    @ViewBuilder
    private var compressCard: some View {
        if appState.activeSessionId != nil {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    Haptics.selection()
                    let context = appState.composerSubmissionContext()
                    dismiss()
                    Task { await appState.executeSlashCommand("/compress", context: context) }
                } label: {
                    Label(AppLocalization.string("Compress Now"), systemImage: "arrow.down.right.and.arrow.up.left")
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!canCompress)
                Text("Summarizes older messages so the chat has room again. The chat and its memory stay.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// As the typed command: not while it already compresses, while a
    /// reply runs (Hermes refuses one mid-turn), or while the composer
    /// can't act at all (reconnecting, a branch or a profile switch).
    private var canCompress: Bool {
        !appState.isCompressingActiveSession
            && appState.turnState == .idle
            && appState.composerIsEnabled
            && !appState.isBranchingChat
            && !appState.isProfileSwitching
    }

    private func loadBreakdown() async {
        // Only the open chat's breakdown, and only while it's still open.
        // Context detail is supplementary to the live ring in the composer.
        guard let loaded = await appState.refreshContextUsage() else { return }
        breakdown = loaded
    }

    /// The breakdown's categories with the color each takes in the bar and
    /// beside its row. Hermes's own colors only when each is one Conduit
    /// knows and no two share one; otherwise (it often names one for all,
    /// or names Conduit doesn't map) they take the palette in turn, so the
    /// categories never all come out amber.
    private var segments: [ContextWindowBar.Segment] {
        guard let categories = breakdown?.categories else { return [] }
        let named = categories.map { colorFor($0.color) }
        let useNamed = named.allSatisfy { $0 != nil }
            && Set(categories.map { $0.color.lowercased() }).count == categories.count
        return categories.enumerated().map { index, category in
            ContextWindowBar.Segment(
                id: category.id,
                label: category.label,
                tokens: category.tokens,
                color: (useNamed ? named[index] : nil)
                    ?? ContextWindowBar.palette[index % ContextWindowBar.palette.count]
            )
        }
    }

    private func colorFor(_ name: String) -> Color? {
        switch name.lowercased() {
        case "blue": return .blue
        case "green": return .green
        case "orange": return .orange
        case "red": return .red
        case "purple": return .purple
        case "pink": return .pink
        case "cyan": return .cyan
        case "amber", "yellow": return .yellow
        default: return nil
        }
    }
}

/// The Context sheet's first line: the window's percent as the biggest
/// thing in the sheet, its tokens beside it, and the prompt cache's pill.
struct ContextHeadline: View {
    let percent: Int
    let used: Int
    let capacity: Int
    let warmUntil: Double?

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Text(verbatim: "\(percent)%")
                .scaledFont(.system(.largeTitle, design: .rounded, weight: .bold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            VStack(alignment: .leading, spacing: 3) {
                Text(AppLocalization.string("of the window is used", table: .settings))
                    .scaledFont(.subheadline.weight(.semibold))
                Text(verbatim: capacity > 0
                     ? AppLocalization.string("\(Self.number(used)) of \(Self.number(capacity)) tokens", table: .settings)
                     : AppLocalization.string("\(Int(used)) tokens", table: .settings))
                    .scaledFont(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                PromptCachePill(warmUntil: warmUntil)
                    .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
    }

    static func number(_ value: Int) -> String {
        value.formatted(.number.locale(AppLocalization.formattingLocale))
    }
}

/// The bar's legend in two columns: each part's colour, name and tokens,
/// and Free, the bar's quiet end, last.
struct ContextLegend: View {
    let segments: [ContextWindowBar.Segment]
    let capacity: Int
    /// The headline's live tokens: the breakdown is read once, so Free never
    /// claims more room than the live count leaves.
    var used: Int = 0

    var body: some View {
        let shown = segments.filter { $0.tokens > 0 }
        let filled = max(shown.reduce(0) { $0 + $1.tokens }, used)
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 18), GridItem(.flexible())], alignment: .leading, spacing: 7) {
            ForEach(shown) { segment in
                row(label: segment.label, tokens: segment.tokens) {
                    Circle().fill(segment.color)
                }
            }
            if capacity - filled > 0 {
                row(label: AppLocalization.string("Free", table: .settings), tokens: capacity - filled) {
                    Circle().strokeBorder(Color.secondary, lineWidth: 1.5)
                }
            }
        }
        .padding(.top, 2)
    }

    private func row<Dot: View>(label: String, tokens: Int, @ViewBuilder dot: () -> Dot) -> some View {
        HStack(spacing: 8) {
            dot()
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)
            Text(verbatim: label)
                .scaledFont(.footnote)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(verbatim: ContextHeadline.number(tokens))
                .scaledFont(.footnote.monospacedDigit().weight(.semibold))
        }
        .accessibilityElement(children: .combine)
    }
}

/// The context window as one bar: a segment per category, sized by its
/// share of the capacity, on a quiet track for what is still free. Before
/// the breakdown loads, one gold segment for the used share.
struct ContextWindowBar: View {
    struct Segment: Identifiable {
        let id: String
        let label: String
        let tokens: Int
        let color: Color
    }

    static let palette: [Color] = [.conduitAccent, .conduitAura, .teal, .pink, .blue, .green, .orange, .purple]

    let segments: [Segment]
    let capacity: Double
    let fallbackFraction: Double

    var body: some View {
        GeometryReader { proxy in
            let shown = segments.filter { $0.tokens > 0 }
            let total = max(capacity, Double(shown.reduce(0) { $0 + $1.tokens }), 1)
            HStack(spacing: 2) {
                if shown.isEmpty {
                    Rectangle()
                        .fill(Color.conduitAccent)
                        .frame(width: proxy.size.width * min(max(fallbackFraction, 0), 1))
                } else {
                    ForEach(shown) { segment in
                        Rectangle()
                            .fill(segment.color)
                            // A sliver stays visible however small its share.
                            .frame(width: max(3, (proxy.size.width - CGFloat(shown.count) * 2) * Double(segment.tokens) / total))
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.08))
            .clipShape(Capsule())
        }
        .frame(height: 10)
        .animation(.easeOut(duration: 0.25), value: segments.map(\.tokens))
    }
}

// MARK: - Settings

struct SettingsSnapshot: Identifiable {
    let id = UUID()
    let server: String?
    /// The dashboard `profile` is on: two can both have a "default".
    let dashboardID: UUID?
    let profile: String
    let defaultProfileName: String
    /// The active profile as people see it: Hermes' display name when set.
    let profileDisplayName: String
    let theme: ThemePreference
    let busyInputMode: BusyInputMode
    let chatResumeBehavior: ChatResumeBehavior
    let chatReturnSurface: ChatReturnSurface
    let displayPreferences: ProfileDisplayPreferences
    let cloudflareAccess: CloudflareAccessCredentials?
    /// The page Settings opens at, for a link (`conduit://settings/calls`).
    var opensAt: ConduitAppLink.SettingsLink?
}

// MARK: - Settings home and detail routes

enum SettingsDestination: Hashable {
    case profile, model, usage, chat, voice, hermesCalls, carPlayWatch, workspace, memory, advanced, capabilities, credentialVault, people, pulse, botDirectory, gateway, conduitPlugin, savedDashboards, appearance, notifications, syncedPreferences, health, location, phone, shortcutInbox, screenQuestion, about, conduitDesktop

    init(_ link: ConduitAppLink.SettingsLink) {
        switch link {
        case .calls: self = .hermesCalls
        case .voice: self = .voice
        case .plugin: self = .conduitPlugin
        case .health: self = .health
        case .location: self = .location
        case .phone: self = .phone
        case .appearance: self = .appearance
        }
    }
}

enum ProfileSettingControl {
    case toggle(defaultValue: Bool)
    case textToggle(onValue: String, offValue: String, defaultValue: Bool)
    case options([String], defaultValue: String)
    case labeledOptions([(value: String, label: String)], defaultValue: String)
    case text(defaultValue: String)
    case number(defaultValue: Double)
    /// One string per line, saved as a list.
    case stringList
    /// An IANA time zone name, blank for the server's local time
    /// (ProfileTimeZone): a text field with this iPhone's zone one tap away,
    /// checked before it is saved.
    case timeZone
}

struct ProfileSettingField: Identifiable {
    let key: String
    let label: String
    let help: String
    let control: ProfileSettingControl
    /// Shown only when the gateway's config schema has the key, so an older
    /// Hermes doesn't offer a setting it would ignore. The schema failing to
    /// load shows it anyway.
    var requiresSchema = false
    var id: String { key }
    /// What its picker offers, so Settings search finds it by a choice.
    var choices: [String] {
        switch control {
        case .options(let options, _): return options + options.map { ProfileConfigValueDisplay.label(forFieldKey: key, $0) }
        case .labeledOptions(let options, _): return options.map(\.label)
        default: return []
        }
    }

    /// The field as this gateway's schema describes it: nil when the schema
    /// lacks a key it requires, and an empty choice list filled from the
    /// schema's own choices.
    func resolved(with schema: ProfileConfigSchema) -> ProfileSettingField? {
        guard !schema.isEmpty else { return self }
        guard let entry = schema[key] else { return requiresSchema ? nil : self }
        if case .options(let options, let defaultValue) = control, options.isEmpty, !entry.options.isEmpty {
            return ProfileSettingField(key: key, label: label, help: help, control: .options(entry.options, defaultValue: defaultValue), requiresSchema: requiresSchema)
        }
        return self
    }
}

/// A titled card of settings on a ProfileConfigSettingsPage.
struct ProfileSettingSection: Identifiable {
    let title: String
    let symbol: String
    let fields: [ProfileSettingField]
    var id: String { title }
}

struct SettingsView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    let snapshot: SettingsSnapshot
    let saveTheme: (ThemePreference) -> Void
    let persistBusyInputMode: (BusyInputMode) async -> Bool
    let persistChatResumeBehavior: (ChatResumeBehavior) -> Void
    let persistChatReturnSurface: (ChatReturnSurface) -> Void
    let loadProfileSettings: ([String]) async -> [String: ProfileSettingValue]
    let persistProfileSetting: (String, ProfileSettingValue) async -> Bool
    let loadProfileConfigOptions: () async -> ProfileConfigOptions
    let loadProfileModelDefaults: () async -> ProfileModelDefaults?
    let persistProfileMainModel: (String, String, String) async -> Bool
    let reconnect: () async -> Bool
    let disconnect: () -> Void
    /// V2's Settings tab: the home page shows this bar (the profile picker)
    /// instead of the sheet's title and close button, in V2's grouping.
    var homeHeader: AnyView? = nil

    @State private var path: [SettingsDestination] = []
    /// Where Settings search is landing on the page it opened.
    @State private var landing: SettingsLanding?
    @State private var openedAtLink = false
    /// Counts main-model saves, so Fast mode's model-dependent choices
    /// reload for the new model.
    @State private var mainModelSaves = 0
    /// Counts provider changes, so the model lists on the page read Hermes'
    /// catalog again.
    @State private var providerChanges = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack(path: $path) {
            SettingsHome(snapshot: snapshot, path: $path, landing: $landing, v2Layout: homeHeader != nil)
                .toolbar(.hidden, for: .navigationBar)
                // The page scrolls under the header and fades out beneath
                // it, as the lists do under theirs.
                .v2EdgeBar(.top) {
                    if let homeHeader {
                        homeHeader
                    } else {
                        ConduitSheetHeader(title: AppLocalization.string("Settings"), close: { dismiss() })
                    }
                }
                // On a wide window every page keeps to a readable column,
                // which widens with a maximized window, its text a size or
                // more larger as it does. Inside the stack: a margin
                // outside it doesn't reach the pages it hosts.
                .readableSettingsColumn()
                // V2's Settings tab: each screen stops above the floating
                // tab bar and fades under it. Nothing in the sheet.
                .v2TabBarClearance()
                .navigationDestination(for: SettingsDestination.self) { destination in
                    // A page Settings search opened lands on the setting.
                    ScrollViewReader { proxy in
                        destinationView(destination)
                            .environment(\.settingsLanding, landing?.page == destination && path.count == 1 ? landing : nil)
                            .environment(\.settingsScroll, proxy)
                            .environment(\.settingsScopes, SettingsScopes(
                                destination,
                                profileName: appState.profileDisplayName(appState.activeProfile),
                                syncs: appState.sharesSyncedPreferences
                            ))
                    }
                    .readableSettingsColumn()
                    .v2TabBarClearance()
                }
        }
        // Back to Settings home: the next page opened lands nowhere unless a
        // search result opens it.
        .onChange(of: path) { _, path in
            if path.isEmpty { landing = nil }
        }
        .preferredColorScheme(appState.themePreference.colorScheme)
        .onAppear {
            // A link's page is already open as the sheet comes up; Back
            // leads to the Settings home.
            guard !openedAtLink, let page = snapshot.opensAt else { return }
            openedAtLink = true
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { path = [SettingsDestination(page)] }
        }
        // V2's tab keeps this view (and its profile bar) across snapshots:
        // a new one, from a profile switch or a settings link, starts the
        // stack over, at the link's page if it has one.
        .onChange(of: snapshot.id) { _, _ in
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { path = snapshot.opensAt.map { [SettingsDestination($0)] } ?? [] }
            landing = nil
        }
    }

    private func wakeSettings(profile: String) -> WakePhraseSettingsModel? {
        guard appState.wakeGatewayID != nil else { return nil }
        let preferences = appState.wakePreferences(forProfile: profile)
        return WakePhraseSettingsModel(
            phrases: preferences.enabledPhrases,
            suggestedPhrase: appState.suggestedWakePhrase(forProfile: profile),
            startsFreshConversation: preferences.startsFreshConversation,
            listensOnCarPlay: appState.wakeListensOnCarPlay,
            listensOverOtherAudio: appState.wakeListensOverOtherAudio,
            isPausedForOtherAudio: appState.isWakePausedForOtherAudio,
            failure: appState.wakeListeningFailure,
            save: { phrases, startsFresh in
                appState.setWakePreferences(
                    WakeProfilePreferences(enabledPhrases: phrases, startsFreshConversation: startsFresh),
                    forProfile: profile
                )
            },
            setListensOnCarPlay: { appState.setWakeListensOnCarPlay($0) },
            setListensOverOtherAudio: { appState.setWakeListensOverOtherAudio($0) },
            listenedPhrases: { appState.wakeListenedPhrases(replacing: $0, forProfile: profile) }
        )
    }

    /// Models & providers > Helper models, for the profile in use.
    private var helperModelSettings: HelperModelsSettingsModel {
        HelperModelsSettingsModel(
            kept: { appState.keptHelperModels() },
            load: { try await appState.loadHelperModels() },
            slot: { slot in
                VoiceReplyModelSettingsModel(
                    kept: { appState.keptHelperModel(task: slot.id) },
                    keptProviders: { appState.keptModelProviders() },
                    load: { try await appState.loadHelperModel(task: slot.id) },
                    loadProviders: { await appState.loadModelProviders() },
                    save: { await appState.setHelperModel($0, confirmed: $1) }
                )
            },
            onOff: { slot in
                guard let words = HelperModelSlot.onOff(task: slot.id) else { return nil }
                // Unset in config, the section shows Hermes' defaults.
                let keys = words.keys
                return HelperModelSwitchModel(
                    kept: { appState.keptProfileSettings(keys: keys) },
                    load: { await appState.readProfileSettings(keys: keys) },
                    save: { await appState.setProfileSetting($0, value: $1) }
                )
            }
        )
    }

    @ViewBuilder
    private func destinationView(_ destination: SettingsDestination) -> some View {
        switch destination {
        case .profile:
            ProfileSettingsDetail(
                profile: snapshot.profile,
                displayName: snapshot.profileDisplayName
            )
        case .model:
            ProfileConfigSettingsPage(
                title: AppLocalization.string("Models & providers", table: .settings),
                subtitle: "",
                fields: Self.modelFields,
                load: loadProfileSettings,
                keptValues: { appState.keptProfileSettings(keys: $0) },
                save: persistProfileSetting,
                fieldsHeader: AppLocalization.string("Speed & limits", table: .settings),
                leadingSection: AnyView(VStack(alignment: .leading, spacing: 24) {
                    if let bridge = appState.dashboardTicketBridge {
                        ModelPageProviders(
                            bridge: bridge,
                            profile: snapshot.profile,
                            profileName: appState.profileDisplayName(snapshot.profile),
                            answers: appState.screenAnswers(profile: snapshot.profile),
                            profiles: { appState.profiles },
                            kept: { appState.keptProfileModelDefaults() },
                            load: loadProfileModelDefaults,
                            makeDefault: { provider, model, reasoning in
                                let saved = await persistProfileMainModel(provider, model, reasoning)
                                if saved { await MainActor.run { mainModelSaves += 1 } }
                                return saved
                            },
                            onChange: { providerChanges += 1 },
                            refresh: mainModelSaves
                        )
                        .id(snapshot.profile)
                    }
                    ProfileModelSettingsDetail(
                        kept: { appState.keptProfileModelDefaults() },
                        load: loadProfileModelDefaults,
                        save: { provider, model, reasoning in
                            let saved = await persistProfileMainModel(provider, model, reasoning)
                            if saved { await MainActor.run { mainModelSaves += 1 } }
                            return saved
                        },
                        refresh: providerChanges + mainModelSaves
                    )
                }),
                trailingSection: AnyView(VStack(alignment: .leading, spacing: 24) {
                    FallbackModelsSettings(
                        keptModels: { appState.keptProfileModelDefaults() },
                        kept: { appState.keptProfileFallbackModels().map { ProfileFallbackChain(entries: $0) } },
                        loadModels: loadProfileModelDefaults,
                        load: { await appState.loadProfileFallbackModels().map { ProfileFallbackChain(entries: $0) } },
                        save: { await appState.setProfileFallbackModels($0.entries) },
                        refresh: providerChanges
                    )
                    HelperModelsSettingsSection(settings: helperModelSettings)
                        .id(snapshot.profile)
                    ImageGenerationSettingsSection()
                }),
                loadSchema: { await appState.loadProfileConfigSchema() },
                keptSchema: { appState.keptProfileConfigSchema() },
                loadExtraOptions: {
                    Self.modelExtraOptions(await loadProfileModelDefaults() ?? appState.keptProfileModelDefaults())
                },
                keptExtraOptions: { appState.keptProfileModelDefaults().map { Self.modelExtraOptions($0) } },
                extraOptionsRefresh: mainModelSaves + providerChanges
            )
        case .chat:
            ChatSettingsDetail(
                busyInputMode: snapshot.busyInputMode,
                persistBusyInputMode: persistBusyInputMode,
                chatResumeBehavior: snapshot.chatResumeBehavior,
                persistChatResumeBehavior: persistChatResumeBehavior,
                chatReturnSurface: snapshot.chatReturnSurface,
                persistChatReturnSurface: persistChatReturnSurface,
                load: loadProfileSettings,
                keptValues: { appState.keptProfileSettings(keys: $0) },
                save: persistProfileSetting,
                loadOptions: loadProfileConfigOptions,
                keptOptions: { appState.keptProfileConfigOptions() },
                loadSchema: { await appState.loadProfileConfigSchema() },
                keptSchema: { appState.keptProfileConfigSchema() }
            )
        case .voice:
            if let bridge = appState.dashboardTicketBridge {
                // One decode per render, not one per seeded field.
                let voicePreferences = appState.activeProfileVoicePreferences
                VoiceSettingsRoute(
                    bridge: bridge,
                    profile: snapshot.profile,
                    profileParameter: { appState.notifierPlugin.dashboardProfileParameter },
                    // Opens on what it showed last time while Hermes is asked.
                    answers: appState.voiceSettingsAnswers(profile: snapshot.profile),
                    profileName: appState.profileDisplayName(snapshot.profile),
                    hermesConnected: appState.isConnected,
                    conversationController: appState.voiceConversationController,
                    actions: VoiceSettingsActions(
                        runASRTest: { await appState.runVoiceASRTest() },
                        runTTSTest: { await appState.runVoiceTTSTest() }
                    ),
                    // The saved switch: while Conduit reconnects, voice isn't
                    // usable yet, but it wasn't turned off.
                    voiceEnabled: appState.activeProfileVoiceSwitch,
                    transcriptionMode: appState.voiceTranscriptionMode,
                    transcriptionModeChosen: voicePreferences.transcriptionMode != nil,
                    speechOutput: voicePreferences.speechOutput,
                    appleSpeechAvailability: appState.appleSpeechAvailability,
                    continuousConversation: appState.continuousConversationEnabled,
                    spokenStopPhrases: voicePreferences.resolvedSpokenStopPhrases,
                    spokenEndConversationPhrases: voicePreferences.resolvedSpokenEndConversationPhrases,
                    setVoiceEnabled: { enabled in
                        await appState.setVoiceEnabled(enabled)
                    },
                    setTranscriptionMode: { mode in
                        await appState.setVoiceTranscriptionMode(mode)
                    },
                    setSpeechOutput: { output in
                        appState.setVoiceSpeechOutput(output)
                    },
                    setContinuousConversation: { enabled in
                        appState.setContinuousConversation(enabled)
                    },
                    setStopPhrases: { phrases in
                        appState.setSpokenStopPhrases(phrases)
                    },
                    setEndConversationPhrases: { phrases in
                        appState.setSpokenEndConversationPhrases(phrases)
                    },
                    geminiLive: GeminiLiveSettingsModel(
                        enabled: appState.isGeminiLiveEnabled,
                        setEnabled: { appState.setGeminiLiveEnabled($0) },
                        checkAvailability: {
                            do {
                                let status = try await appState.geminiLiveTokenClient.availability()
                                await MainActor.run { appState.noteWatchCallVoice(.geminiLive, ready: status.isAvailable) }
                                return .success(status)
                            } catch {
                                return .failure(error)
                            }
                        },
                        search: appState.geminiLiveSearchMode,
                        setSearch: { appState.setGeminiLiveSearchMode($0) },
                        voice: appState.geminiLiveVoice,
                        setVoice: { appState.setGeminiLiveVoice($0) },
                        thinking: appState.geminiLiveThinking,
                        setThinking: { appState.setGeminiLiveThinking($0) },
                        memory: appState.geminiLiveMemoryEnabled,
                        setMemory: { appState.setGeminiLiveMemoryEnabled($0) },
                        watchMemoryPending: appState.watchMemorySyncPending(.geminiLive),
                        personality: appState.geminiLivePersonalityEnabled,
                        setPersonality: { appState.setGeminiLivePersonalityEnabled($0) },
                        saveCalls: appState.voiceCallSavingEnabled,
                        setSaveCalls: { appState.setVoiceCallSavingEnabled($0) },
                        speakerBargeIn: appState.liveVoiceSpeakerBargeInEnabled,
                        setSpeakerBargeIn: { appState.setLiveVoiceSpeakerBargeInEnabled($0) },
                        keptStatus: appState.keptLiveVoiceStatus(.geminiLive),
                        keepStatus: appState.liveVoiceStatusKeeper(.geminiLive)
                    ),
                    qwenLive: GeminiLiveSettingsModel(
                        enabled: appState.isQwenLiveEnabled,
                        setEnabled: { appState.setQwenLiveEnabled($0) },
                        checkAvailability: {
                            do {
                                let status = try await appState.qwenLiveTokenClient.availability()
                                await MainActor.run { appState.noteWatchCallVoice(.qwenLive, ready: status.isAvailable) }
                                return .success(status)
                            } catch {
                                return .failure(error)
                            }
                        },
                        search: appState.qwenLiveSearchMode,
                        setSearch: { appState.setQwenLiveSearchMode($0) },
                        voice: appState.qwenLiveVoice,
                        setVoice: { appState.setQwenLiveVoice($0) },
                        memory: appState.qwenLiveMemoryEnabled,
                        setMemory: { appState.setQwenLiveMemoryEnabled($0) },
                        watchMemoryPending: appState.watchMemorySyncPending(.qwenLive),
                        personality: appState.qwenLivePersonalityEnabled,
                        setPersonality: { appState.setQwenLivePersonalityEnabled($0) },
                        saveCalls: appState.voiceCallSavingEnabled,
                        setSaveCalls: { appState.setVoiceCallSavingEnabled($0) },
                        speakerBargeIn: appState.liveVoiceSpeakerBargeInEnabled,
                        setSpeakerBargeIn: { appState.setLiveVoiceSpeakerBargeInEnabled($0) },
                        provider: .qwenLive,
                        keptStatus: appState.keptLiveVoiceStatus(.qwenLive),
                        keepStatus: appState.liveVoiceStatusKeeper(.qwenLive)
                    ),
                    gptLive: GPTLiveSettingsModel(
                        enabled: appState.isGPTLiveEnabled,
                        setEnabled: { appState.setGPTLiveEnabled($0) },
                        checkAvailability: { billing in
                            do {
                                return .success(try await appState.checkGPTLive(billing))
                            } catch {
                                return .failure(error)
                            }
                        },
                        voice: appState.gptLiveVoice,
                        // A custom voice's ID is saved as its field goes, a
                        // switch of profile or dashboard included: never on
                        // the next one.
                        setVoice: { voice in
                            guard appState.activeProfile == snapshot.profile, appState.activeDashboardID == snapshot.dashboardID else { return }
                            appState.setGPTLiveVoice(voice)
                        },
                        memory: appState.gptLiveMemoryEnabled,
                        setMemory: { appState.setGPTLiveMemoryEnabled($0) },
                        watchMemoryPending: appState.watchMemorySyncPending(.gptLive),
                        personality: appState.gptLivePersonalityEnabled,
                        setPersonality: { appState.setGPTLivePersonalityEnabled($0) },
                        saveCalls: appState.voiceCallSavingEnabled,
                        setSaveCalls: { appState.setVoiceCallSavingEnabled($0) },
                        billing: appState.gptLiveBilling,
                        setBilling: { appState.setGPTLiveBilling($0) },
                        apiVoice: appState.gptLiveAPIVoice,
                        setAPIVoice: { voice in
                            guard appState.activeProfile == snapshot.profile, appState.activeDashboardID == snapshot.dashboardID else { return }
                            appState.setGPTLiveAPIVoice(voice)
                        },
                        nousVoice: appState.gptLiveNousVoice,
                        setNousVoice: { appState.setGPTLiveNousVoice($0) },
                        apiMaxMinutes: appState.gptLiveAPIMaxMinutes,
                        setAPIMaxMinutes: { appState.setGPTLiveAPIMaxMinutes($0) },
                        apiHermesCalls: appState.gptLiveAPIHermesCalls,
                        setAPIHermesCalls: { appState.setGPTLiveAPIHermesCalls($0) },
                        nousHermesCalls: appState.gptLiveNousHermesCalls,
                        setNousHermesCalls: { appState.setGPTLiveNousHermesCalls($0) },
                        keptStatus: appState.keptLiveVoiceStatus(.gptLive),
                        keepStatus: appState.gptLiveStatusKeeper()
                    ),
                    grokLive: GrokLiveSettingsModel(
                        enabled: appState.isGrokLiveEnabled,
                        setEnabled: { appState.setGrokLiveEnabled($0) },
                        checkAvailability: {
                            do {
                                let status = try await appState.grokLiveClient.availability()
                                await MainActor.run { appState.noteWatchCallVoice(.grokLive, ready: status.isAvailable) }
                                return .success(status)
                            } catch {
                                return .failure(error)
                            }
                        },
                        memory: appState.grokLiveMemoryEnabled,
                        setMemory: { appState.setGrokLiveMemoryEnabled($0) },
                        watchMemoryPending: appState.watchMemorySyncPending(.grokLive),
                        personality: appState.grokLivePersonalityEnabled,
                        setPersonality: { appState.setGrokLivePersonalityEnabled($0) },
                        saveCalls: appState.voiceCallSavingEnabled,
                        setSaveCalls: { appState.setVoiceCallSavingEnabled($0) },
                        speakerBargeIn: appState.liveVoiceSpeakerBargeInEnabled,
                        setSpeakerBargeIn: { appState.setLiveVoiceSpeakerBargeInEnabled($0) },
                        keptStatus: appState.keptLiveVoiceStatus(.grokLive),
                        keepStatus: appState.liveVoiceStatusKeeper(.grokLive)
                    ),
                    localLive: LocalLiveSettingsModel(
                        enabled: appState.isLocalLiveEnabled,
                        setEnabled: { appState.setLocalLiveEnabled($0) },
                        agent: appState.isLocalLiveAgent,
                        setAgent: { appState.setLocalLiveAgent($0) },
                        personality: appState.localLivePersonalityEnabled,
                        setPersonality: { appState.setLocalLivePersonalityEnabled($0) },
                        speakerBargeIn: appState.liveVoiceSpeakerBargeInEnabled,
                        setSpeakerBargeIn: { appState.setLiveVoiceSpeakerBargeInEnabled($0) }
                    ),
                    // Local Live's agent mode reads the style too; its
                    // hands-free option (Hermes answers each turn) doesn't.
                    liveStyle: appState.isQwenLiveEnabled || appState.isGeminiLiveEnabled || appState.isGPTLiveEnabled || appState.isGrokLiveEnabled
                        || (appState.isLocalLiveEnabled && appState.isLocalLiveAgent)
                        ? LiveVoiceStyleSettingsModel(
                            profile: appState.activeProfile,
                            style: appState.liveVoiceStyle,
                            setStyle: { [profile = appState.activeProfile] style in
                                appState.setLiveVoiceStyle(style, profile: profile)
                            },
                            preview: { [profile = appState.activeProfile] in
                                appState.liveVoiceInstructionsPreview(profile: profile)
                            }
                        )
                        : nil,
                    voiceJobs: VoiceJobModelSettingsModel(
                        provider: voicePreferences.voiceJobProvider,
                        model: voicePreferences.voiceJobModel,
                        reasoningEffort: voicePreferences.voiceJobReasoningEffort,
                        keptProviders: { appState.keptModelProviders() },
                        loadProviders: { await appState.loadModelProviders() },
                        save: { provider, model, reasoning in
                            appState.setVoiceJobModel(provider: provider, model: model, reasoningEffort: reasoning)
                        }
                    ),
                    voiceReplies: VoiceReplyModelSettingsModel(
                        kept: { appState.keptVoiceReplyModel() },
                        keptProviders: { appState.keptModelProviders() },
                        load: { try await appState.loadVoiceReplyModel() },
                        loadProviders: { await appState.loadModelProviders() },
                        save: { await appState.setVoiceReplyModel($0, confirmed: $1) }
                    ),
                    wake: wakeSettings(profile: snapshot.profile),
                    lockedListening: VoiceLockedListeningSettingsModel(
                        enabled: appState.keepVoiceListeningWhenLocked,
                        setEnabled: { appState.setKeepVoiceListeningWhenLocked($0) }
                    ),
                    pushToTalk: VoicePushToTalkSettingsModel(
                        enabled: appState.voicePushToTalkEnabled,
                        setEnabled: { appState.setVoicePushToTalk($0) }
                    ),
                    turnPause: VoiceTurnPauseSettingsModel(
                        choice: appState.voiceTurnPause,
                        setChoice: { appState.setVoiceTurnPause($0) }
                    ),
                    // Only V2 has the big button beside a chat.
                    chatVoiceButton: V2ShellPreference.isOn ? ChatVoiceButtonSettingsModel(
                        choice: ChatVoiceButtonAction.offeredChoice(appState.chatVoiceButtonOverride),
                        appChoice: ChatVoiceButtonAction.resolved(
                            profile: nil,
                            app: UserDefaults.standard.string(forKey: ChatVoiceButtonAction.key)
                        ),
                        setChoice: { appState.setChatVoiceButtonOverride($0) }
                    ) : nil,
                    speakerTalkOver: VoiceSpeakerTalkOverSettingsModel(
                        enabled: appState.liveVoiceSpeakerBargeInEnabled,
                        setEnabled: { appState.setLiveVoiceSpeakerBargeInEnabled($0) }
                    ),
                    callSaves: VoiceCallSaveStatusModel(
                        pendingCount: appState.pendingVoiceCallSaves,
                        blocked: appState.voiceCallSavesBlocked,
                        isSaving: appState.isSavingQueuedVoiceCalls,
                        lastResult: appState.voiceCallSaveNowResult,
                        isWaitingOnCall: appState.isLiveVoiceCallActive,
                        saveNow: { await appState.saveQueuedVoiceCallsNow() }
                    ),
                    agentSettingsChanged: appState.notifierPlugin.reports(AgentSettingsSync.capability)
                        ? { Task { await appState.syncAgentSettings() } }
                        : nil
                )
                // A change Hermes made reseeds the page's values. A switch of
                // profile or dashboard ends the page as it was, so what it
                // saves as it goes still checks the ones it opened on.
                .id("\(snapshot.id)|\(appState.agentSettings.revision)")
                .task { await appState.syncAgentSettings() }
            } else {
                SettingsDetailContainer {
                    ConduitSettingsSection(title: AppLocalization.string("Voice"), symbol: "mic.slash", tint: .orange) {
                        Text("Connect to Hermes to configure voice for this profile.")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        case .workspace:
            ProfileConfigSettingsPage(
                title: AppLocalization.string("Approvals & safety", table: .settings),
                subtitle: AppLocalization.string("Working defaults and safeguards for this profile.", table: .settings),
                fields: [],
                load: loadProfileSettings,
                keptValues: { appState.keptProfileSettings(keys: $0) },
                save: persistProfileSetting,
                sections: Self.workspaceSections,
                loadSchema: { await appState.loadProfileConfigSchema() },
                keptSchema: { appState.keptProfileConfigSchema() }
            )
        case .memory:
            MemorySettingsDetail(
                load: loadProfileSettings,
                keptValues: { appState.keptProfileSettings(keys: $0) },
                save: persistProfileSetting,
                loadOptions: loadProfileConfigOptions,
                keptOptions: { appState.keptProfileConfigOptions() },
                loadModels: loadProfileModelDefaults,
                keptModels: { appState.keptProfileModelDefaults() },
                loadSchema: { await appState.loadProfileConfigSchema() },
                keptSchema: { appState.keptProfileConfigSchema() },
                sections: Self.memorySections,
                loadDelegationPaused: { await appState.loadDelegationPaused() },
                keptDelegationPaused: { appState.keptDelegationPaused() },
                setDelegationPaused: { await appState.setDelegationPaused($0) },
                routing: DelegationRoutingActions(
                    kept: { appState.keptDelegationRouting() },
                    load: { try await appState.loadDelegationRouting() },
                    choose: { try await appState.chooseDelegationMode($0) },
                    saveModelRoutes: { try await appState.saveDelegationModelRoutes($0) },
                    saveProfileRoutes: { try await appState.saveDelegationProfileRoutes($0) },
                    keptModels: { appState.keptProfileModelDefaults() },
                    loadModels: loadProfileModelDefaults
                ),
                keptDelegateFallbacks: { appState.keptDelegateFallbackModels() },
                loadDelegateFallbacks: { await appState.loadDelegateFallbackModels() },
                saveDelegateFallbacks: { await appState.setDelegateFallbackModels($0) }
            )
        case .advanced:
            ProfileConfigSettingsPage(
                title: AppLocalization.string("Advanced"),
                subtitle: AppLocalization.string("Limits and runtime defaults for this profile. Most profiles never need to change these.", table: .settings),
                fields: [],
                load: loadProfileSettings,
                keptValues: { appState.keptProfileSettings(keys: $0) },
                save: persistProfileSetting,
                sections: Self.advancedSections,
                loadSchema: { await appState.loadProfileConfigSchema() },
                keptSchema: { appState.keptProfileConfigSchema() }
            )
        case .usage:
            UsageSettingsDetail()
        case .capabilities:
            CapabilitiesView()
        case .credentialVault:
            CredentialVaultSettingsPage()
        case .people:
            PeopleSettingsPage()
        case .pulse:
            PulseSettingsPage()
        case .botDirectory:
            BotDirectorySettingsPage()
        case .gateway:
            // V2's Settings names this row Connection, so its page does too.
            GatewaySettingsDetail(title: homeHeader != nil ? AppLocalization.string("Connection") : AppLocalization.string("Gateway"), snapshot: snapshot, reconnect: reconnect, disconnect: disconnect, close: { dismiss() }, saveCloudflareAccess: appState.saveCloudflareAccess, removeCloudflareAccess: appState.removeCloudflareAccess, customHeaders: appState.customHeaders(), saveCustomHeaders: appState.saveCustomHeaders)
        case .conduitPlugin:
            ConduitPluginSettingsDetail()
        case .savedDashboards:
            SavedDashboardsSettingsDetail(close: { dismiss() })
        case .appearance:
            AppearanceSettingsDetail(theme: appState.themePreference, saveTheme: saveTheme)
        case .notifications:
            NotificationsSettingsDetail()
        case .syncedPreferences:
            SyncedPreferencesSettingsDetail(controller: appState.syncedPreferences)
        case .hermesCalls:
            HermesCallsSettingsPage(
                model: HermesCallSettingsModel(
                    profile: appState.activeProfile,
                    dashboardID: appState.activeDashboardID,
                    botName: appState.hermesCallContactName(appState.activeProfile),
                    status: appState.activeHermesCallsStatus,
                    load: {
                        await appState.refreshHermesCallsStatus()
                        return appState.activeHermesCallsStatus != nil
                    },
                    current: { appState.activeHermesCallsStatus?.settings },
                    save: { [profile = appState.activeProfile, dashboardID = appState.activeDashboardID] settings in
                        await appState.saveHermesCallSettings(settings, profile: profile, dashboardID: dashboardID)
                    },
                    places: appState.locationPlacesForCalls
                ),
                hearsMissedCalls: appState.supportsHermesCallOutcomes,
                startTestCall: {
                    dismiss()
                    Task { await appState.startHermesTestCall() }
                },
                startWatch: { note in
                    dismiss()
                    Task { await appState.startHermesWatch(for: note) }
                },
                ringsTestCall: appState.supportsHermesTestRing
            )
                .navigationTitle("Calls from Hermes")
        case .health:
            HealthSettingsPage(engine: appState.healthSync)
        case .location:
            LocationSettingsPage(controller: LocationSharingController.shared, engine: LocationSharingController.shared.engine)
        case .phone:
            PhoneSettingsPage(engine: appState.phoneSync)
        case .shortcutInbox:
            ShortcutInboxSettingsPage()
        case .carPlayWatch:
            SettingsDetailContainer(saysScope: true) {
                HandsFreeProfileSettingsSection()
                CarPlaySettingsSection()
                WatchSettingsSection()
            }
                .navigationTitle(AppLocalization.string("CarPlay & Watch", table: .settings))
        case .screenQuestion:
            SettingsDetailContainer {
                ScreenQuestionSettingsSection()
                ScreenQuestionHowItWorksSection()
            }
                .navigationTitle("Ask Hermes About Screen")
        case .about:
            AboutSettingsDetail(profile: snapshot.profile)
        case .conduitDesktop:
            ConduitDesktopSettingsDetail()
        }
    }

    static var workspaceFields: [ProfileSettingField] { workspaceSections.flatMap(\.fields) }

    static var workspaceSections: [ProfileSettingSection] { [
        ProfileSettingSection(title: AppLocalization.string("Workspace"), symbol: "folder", fields: [
            .init(key: "terminal.cwd", label: AppLocalization.string("Default working directory"), help: AppLocalization.string("Server-side path for new workspaces.", table: .settings), control: .text(defaultValue: "")),
            .init(key: "code_execution.mode", label: AppLocalization.string("Code execution mode", table: .settings), help: AppLocalization.string("Default execution boundary.", table: .settings), control: .options(["project", "strict"], defaultValue: "project")),
            .init(key: "terminal.persistent_shell", label: AppLocalization.string("Persistent shell", table: .settings), help: AppLocalization.string("SSH backend: keep exported variables between commands. The working directory always carries over.", table: .settings), control: .toggle(defaultValue: true), requiresSchema: true),
            .init(key: "terminal.env_passthrough", label: AppLocalization.string("Environment passthrough", table: .settings), help: AppLocalization.string("Environment variables passed into tool commands, one per line.", table: .settings), control: .stringList, requiresSchema: true),
            .init(key: "file_read_max_chars", label: AppLocalization.string("File read limit", table: .settings), help: AppLocalization.string("Most characters Hermes reads from a file in one request.", table: .settings), control: .number(defaultValue: 100_000), requiresSchema: true),
        ]),
        ProfileSettingSection(title: AppLocalization.string("Safety"), symbol: "checkmark.shield", fields: [
            .init(key: "approvals.mode", label: AppLocalization.string("Approval mode", table: .settings), help: AppLocalization.string("Manual asks before every action that needs approval, Smart lets Hermes judge each action and ask when it's risky, and Off runs without asking. It applies to every chat in this profile, and the Model sheet changes it too.", table: .settings), control: .options(["manual", "smart", "off"], defaultValue: "smart")),
            .init(key: "approvals.timeout", label: AppLocalization.string("Approval timeout", table: .settings), help: AppLocalization.string("Seconds an approval request waits before it times out.", table: .settings), control: .number(defaultValue: 300), requiresSchema: true),
            .init(key: "agent.clarify_timeout", label: AppLocalization.string("Question timeout", table: .settings), help: AppLocalization.string("Seconds a question from Hermes waits for your answer before Hermes goes on without one. 0 means no limit.", table: .settings), control: .number(defaultValue: 90), requiresSchema: true),
            .init(key: "approvals.mcp_reload_confirm", label: AppLocalization.string("Confirm connector reloads", table: .settings), help: AppLocalization.string("Ask before Hermes reloads its MCP connectors.", table: .settings), control: .toggle(defaultValue: true), requiresSchema: true),
            .init(key: "command_allowlist", label: AppLocalization.string("Command allowlist", table: .settings), help: AppLocalization.string("Command patterns you approved permanently, one per line. Remove a line to be asked again.", table: .settings), control: .stringList, requiresSchema: true),
            .init(key: "security.redact_secrets", label: AppLocalization.string("Redact secrets", table: .settings), help: AppLocalization.string("Hide detected credentials from tool output where possible.", table: .settings), control: .toggle(defaultValue: true)),
            .init(key: "security.allow_private_urls", label: AppLocalization.string("Allow private URLs", table: .settings), help: AppLocalization.string("Permit tool access to private-network URLs.", table: .settings), control: .toggle(defaultValue: false)),
            .init(key: "checkpoints.enabled", label: AppLocalization.string("File checkpoints", table: .settings), help: AppLocalization.string("Snapshot files before Hermes edits them, so changes can be rolled back.", table: .settings), control: .toggle(defaultValue: false), requiresSchema: true),
        ]),
        ProfileSettingSection(title: AppLocalization.string("Browser", table: .settings), symbol: "globe", fields: [
            .init(key: "browser.use_real_profile", label: AppLocalization.string("Use my real browser profile", table: .settings), help: AppLocalization.string("Browse with a copy of the host's default Chromium browser profile, including its logins.", table: .settings), control: .toggle(defaultValue: false), requiresSchema: true),
            .init(key: "browser.allow_private_urls", label: AppLocalization.string("Browser private URLs", table: .settings), help: AppLocalization.string("Let the browser open private-network addresses.", table: .settings), control: .toggle(defaultValue: false), requiresSchema: true),
            .init(key: "browser.auto_local_for_private_urls", label: AppLocalization.string("Local browser for private URLs", table: .settings), help: AppLocalization.string("Open private-network addresses in a local browser even when a cloud browser is set up.", table: .settings), control: .toggle(defaultValue: true), requiresSchema: true),
        ]),
    ]
    }

    static var memoryFields: [ProfileSettingField] { memorySections.flatMap(\.fields) }

    static var memorySections: [ProfileSettingSection] { [
        ProfileSettingSection(title: AppLocalization.string("Memory"), symbol: "brain.head.profile", fields: [
            .init(key: "memory.provider", label: AppLocalization.string("Memory provider", table: .settings), help: AppLocalization.string("Provider used for long-term memory.", table: .settings), control: .options([], defaultValue: "")),
            .init(key: "memory.memory_enabled", label: AppLocalization.string("Long-term memory", table: .settings), help: AppLocalization.string("Allow Hermes to retain relevant working memory.", table: .settings), control: .toggle(defaultValue: true)),
            .init(key: "memory.user_profile_enabled", label: AppLocalization.string("User profile memory", table: .settings), help: AppLocalization.string("Allow Hermes to maintain user preferences.", table: .settings), control: .toggle(defaultValue: true)),
            .init(key: "memory.memory_char_limit", label: AppLocalization.string("Memory budget", table: .settings), help: AppLocalization.string("Most characters of saved memory Hermes keeps.", table: .settings), control: .number(defaultValue: 2200), requiresSchema: true),
            .init(key: "memory.user_char_limit", label: AppLocalization.string("Profile budget", table: .settings), help: AppLocalization.string("Most characters of user profile Hermes keeps.", table: .settings), control: .number(defaultValue: 1375), requiresSchema: true),
        ]),
        ProfileSettingSection(title: AppLocalization.string("Context"), symbol: "circle.dotted.circle", fields: [
            .init(key: "context.engine", label: AppLocalization.string("Context engine", table: .settings), help: AppLocalization.string("Installed context-management engine.", table: .settings), control: .options([], defaultValue: "compressor")),
            .init(key: "compression.enabled", label: AppLocalization.string("Context compression", table: .settings), help: AppLocalization.string("Compress older context when the window becomes crowded.", table: .settings), control: .toggle(defaultValue: true)),
            .init(key: "compression.threshold", label: AppLocalization.string("Compression threshold", table: .settings), help: AppLocalization.string("Fraction of the context window that starts compression.", table: .settings), control: .number(defaultValue: 0.8)),
            .init(key: "compression.target_ratio", label: AppLocalization.string("Compression target", table: .settings), help: AppLocalization.string("Fraction retained after compression.", table: .settings), control: .number(defaultValue: 0.5)),
            .init(key: "compression.protect_last_n", label: AppLocalization.string("Protected recent messages", table: .settings), help: AppLocalization.string("Recent messages left intact by compression.", table: .settings), control: .number(defaultValue: 8)),
            .init(key: "compression.codex_gpt55_autoraise", label: AppLocalization.string("Codex compression auto-raise", table: .settings), help: AppLocalization.string("Start compression at 85% for supported ChatGPT Codex sign-in models.", table: .settings), control: .toggle(defaultValue: true), requiresSchema: true),
            .init(key: "auxiliary.compression.timeout", label: AppLocalization.string("Compression timeout", table: .settings), help: AppLocalization.string("Seconds to wait for the compression model on each call. Raise it for slow local models.", table: .settings), control: .number(defaultValue: 120), requiresSchema: true),
        ]),
        ProfileSettingSection(title: AppLocalization.string("Delegation", table: .settings), symbol: "point.3.connected.trianglepath.dotted", fields: [
            .init(key: "delegation.max_concurrent_children", label: AppLocalization.string("Concurrent delegate agents", table: .settings), help: AppLocalization.string("Maximum child agents that can work at once.", table: .settings), control: .number(defaultValue: 10)),
            .init(key: "delegation.max_iterations", label: AppLocalization.string("Delegate turn limit", table: .settings), help: AppLocalization.string("Most turns one delegate agent can take.", table: .settings), control: .number(defaultValue: 250), requiresSchema: true),
            .init(key: "delegation.child_timeout_seconds", label: AppLocalization.string("Delegate timeout", table: .settings), help: AppLocalization.string("Seconds before a delegate agent is stopped. 0 means no limit.", table: .settings), control: .number(defaultValue: 0), requiresSchema: true),
            .init(key: "delegation.max_spawn_depth", label: AppLocalization.string("Delegation depth", table: .settings), help: AppLocalization.string("Levels of delegate agents that can start their own. 1 means delegates can't.", table: .settings), control: .number(defaultValue: 1), requiresSchema: true),
            .init(key: "delegation.orchestrator_enabled", label: AppLocalization.string("Coordinating delegates", table: .settings), help: AppLocalization.string("Let a delegate agent start and coordinate its own delegates, up to the depth above.", table: .settings), control: .toggle(defaultValue: true), requiresSchema: true),
            .init(key: "delegation.subagent_auto_approve", label: AppLocalization.string("Delegates approve commands", table: .settings), help: AppLocalization.string("Delegate agents can't ask you. On, they approve a command once; off, they decline it.", table: .settings), control: .toggle(defaultValue: false), requiresSchema: true),
            .init(key: "delegation.independent_completions", label: AppLocalization.string("Results as each finishes", table: .settings), help: AppLocalization.string("Background delegate agents report one by one, not all together at the end.", table: .settings), control: .toggle(defaultValue: false), requiresSchema: true),
            .init(key: "delegation.gateway_mode", label: AppLocalization.string("Delegation in chats", table: .settings), help: AppLocalization.string("Inline waits for delegates inside the reply; Background lets the reply finish first. Auto is inline when progress messages are off.", table: .settings), control: .labeledOptions([
                (value: "auto", label: AppLocalization.string("Auto")),
                (value: "inline", label: AppLocalization.string("Inline", table: .settings)),
                (value: "background", label: AppLocalization.string("Background")),
            ], defaultValue: "auto"), requiresSchema: true),
            .init(key: "delegation.inherit_mcp_toolsets", label: AppLocalization.string("Delegates keep connectors", table: .settings), help: AppLocalization.string("A delegate given fewer tools still keeps your connectors' tools.", table: .settings), control: .toggle(defaultValue: true), requiresSchema: true),
            .init(key: "delegation.max_summary_chars", label: AppLocalization.string("Delegate result limit", table: .settings), help: AppLocalization.string("Most characters of one delegate's result; the rest is saved to a file. 0 means no limit.", table: .settings), control: .number(defaultValue: 24000), requiresSchema: true),
            .init(key: "delegation.compression_threshold_tokens", label: AppLocalization.string("Delegate compression cap", table: .settings), help: AppLocalization.string("Tokens at which a delegate compresses its context, 16000 or more. 0 follows the main setting.", table: .settings), control: .number(defaultValue: 0), requiresSchema: true),
            .init(key: "delegation.surface_child_process_notifications", label: AppLocalization.string("Delegate command alerts", table: .settings), help: AppLocalization.string("Tell the chat when a delegate's background command finishes or matches what it watches for.", table: .settings), control: .toggle(defaultValue: false), requiresSchema: true),
            .init(key: "delegation.prefix_stagger_seconds", label: AppLocalization.string("Delegate start wait", table: .settings), help: AppLocalization.string("Seconds delegates started together wait for the first to begin answering, so they share its cached prompt. 0 means off.", table: .settings), control: .number(defaultValue: 0), requiresSchema: true),
        ]),
    ]
    }

    /// Choices the Model page's fields gain from its main model: Ultrafast,
    /// when the model offers it.
    nonisolated static func modelExtraOptions(_ defaults: ProfileModelDefaults?) -> [String: [String]] {
        defaults?.mainModelOffersUltrafast == true ? ["agent.service_tier": ["ultrafast"]] : [:]
    }

    static var modelFields: [ProfileSettingField] { [
        .init(key: "agent.service_tier", label: AppLocalization.string("Fast mode"), help: AppLocalization.string("When Hermes asks the provider for faster priority processing, on models that offer it.", table: .settings), control: .options([], defaultValue: ""), requiresSchema: true),
        .init(key: "model_context_length", label: AppLocalization.string("Context window", table: .settings), help: AppLocalization.string("Overrides the main model's context window, in tokens. 0 uses the model's own size.", table: .settings), control: .number(defaultValue: 0), requiresSchema: true),
    ]
    }

    static var advancedFields: [ProfileSettingField] { advancedSections.flatMap(\.fields) }

    static var advancedSections: [ProfileSettingSection] { [
        ProfileSettingSection(title: AppLocalization.string("Runtime", table: .settings), symbol: "cpu", fields: [
            .init(key: "agent.max_turns", label: AppLocalization.string("Turn limit", table: .settings), help: AppLocalization.string("Most tool-calling turns before Hermes stops a run. 0 means no limit.", table: .settings), control: .number(defaultValue: 0), requiresSchema: true),
            .init(key: "agent.api_max_retries", label: AppLocalization.string("API retries", table: .settings), help: AppLocalization.string("How many times Hermes retries a failed model request.", table: .settings), control: .number(defaultValue: 3), requiresSchema: true),
        ]),
        ProfileSettingSection(title: AppLocalization.string("Terminal"), symbol: "terminal", fields: [
            .init(key: "terminal.timeout", label: AppLocalization.string("Command timeout", table: .settings), help: AppLocalization.string("Seconds a terminal command can run.", table: .settings), control: .number(defaultValue: 180), requiresSchema: true),
            .init(key: "terminal.docker_image", label: AppLocalization.string("Docker image", table: .settings), help: AppLocalization.string("Image used when the terminal backend is Docker.", table: .settings), control: .text(defaultValue: ""), requiresSchema: true),
            .init(key: "terminal.singularity_image", label: AppLocalization.string("Singularity image", table: .settings), help: AppLocalization.string("Image used when the terminal backend is Singularity.", table: .settings), control: .text(defaultValue: ""), requiresSchema: true),
            .init(key: "terminal.modal_image", label: AppLocalization.string("Modal image", table: .settings), help: AppLocalization.string("Image used when the terminal backend is Modal.", table: .settings), control: .text(defaultValue: ""), requiresSchema: true),
            .init(key: "terminal.daytona_image", label: AppLocalization.string("Daytona image", table: .settings), help: AppLocalization.string("Image used when the terminal backend is Daytona.", table: .settings), control: .text(defaultValue: ""), requiresSchema: true),
        ]),
        ProfileSettingSection(title: AppLocalization.string("Files & output", table: .settings), symbol: "doc.text", fields: [
            .init(key: "tool_output.max_bytes", label: AppLocalization.string("Terminal output limit", table: .settings), help: AppLocalization.string("Most bytes of command output Hermes reads.", table: .settings), control: .number(defaultValue: 50_000), requiresSchema: true),
            .init(key: "tool_output.max_lines", label: AppLocalization.string("File page limit", table: .settings), help: AppLocalization.string("Most lines Hermes reads from a file at once.", table: .settings), control: .number(defaultValue: 2000), requiresSchema: true),
            .init(key: "tool_output.max_line_length", label: AppLocalization.string("Line length limit", table: .settings), help: AppLocalization.string("Longer lines are cut to this many characters.", table: .settings), control: .number(defaultValue: 2000), requiresSchema: true),
            .init(key: "checkpoints.max_snapshots", label: AppLocalization.string("Checkpoint limit", table: .settings), help: AppLocalization.string("Most file snapshots kept for rolling back.", table: .settings), control: .number(defaultValue: 20), requiresSchema: true),
        ]),
        ProfileSettingSection(title: AppLocalization.string("Updates", table: .settings), symbol: "arrow.down.circle", fields: [
            .init(key: "updates.non_interactive_local_changes", label: AppLocalization.string("Local changes on update", table: .settings), help: AppLocalization.string("When Hermes updates itself from an app, keep local source edits or throw them away. Terminal updates always ask.", table: .settings), control: .options(["stash", "discard"], defaultValue: "stash"), requiresSchema: true),
        ]),
    ]
    }
}

private struct SettingsHome: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// Redraws when an inbox's key or waiting events change (showsShortcutInboxSettings).
    @ObservedObject private var shortcutInbox = ShortcutInboxLocalState.shared
    @ObservedObject private var guestApp = GuestApp.shared
    let snapshot: SettingsSnapshot
    @Binding var path: [SettingsDestination]
    @Binding var landing: SettingsLanding?
    /// V2's grouping: the selected profile first, then Voice, Hermes, App.
    var v2Layout = false
    /// Settings search: kept while a result's page is open, so Back comes
    /// back to the results.
    @State private var query = ""
    @State private var searchIndexCache = SettingsSearch.IndexCache()
    @FocusState private var searchFocused: Bool
    @EnvironmentObject private var appState: AppState
    @Environment(\.v2Shell) private var shell
    @State private var showProfileManager = false
    /// Round 5: the Settings entry into the existing Connection Setup
    /// assistant, seeded from the current configuration.
    @State private var connectionSetupSeed: ConnectionSetupSeed?
    /// Set by the wizard's completion when the applied plan changes the
    /// saved configuration; surfaced as an alert only after the wizard sheet
    /// has dismissed (one presentation context at a time).
    @State private var pendingAppliedNotice = false
    @State private var appliedConnectionNotice = false
    /// The saved dashboard an edited address already belongs to: the apply
    /// was refused, and says so the same way once the wizard has gone.
    @State private var pendingAddressOwner: String?
    @State private var addressOwner: String?

    /// Per-presentation seed for the wizard, built once when the row is
    /// tapped so the Keychain reads stay off the render path.
    private struct ConnectionSetupSeed: Identifiable {
        let url: String
        let username: String
        let password: String
        let cloudflareAccess: CloudflareAccessCredentials?
        var id: String { url }
    }

    var body: some View {
        ZStack {
            // V2: the tab roots' backdrop in the profile's glow, held still
            // like a settings page's.
            if v2Layout {
                V2Backdrop(drifts: false)
            } else {
                ConduitBackdrop()
            }
            ScrollView {
                VStack(spacing: v2Layout ? 24 : 14) {
                    SettingsSearchField(query: $query, focused: $searchFocused)
                    if searching {
                        SettingsSearchResults(results: SettingsSearch.search(searchIndex, query: query), query: query, open: openResult)
                    } else {
                        // Erased: home's groups as part of one nested view
                        // type overflowed the main thread's stack on iOS 18
                        // (build 264).
                        AnyView(homeContent)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, v2Layout ? 8 : 16)
                .padding(.bottom, v2Layout ? 24 : 16)
            }
            .scrollDismissesKeyboard(.interactively)
            // A profile switch from the bar above slides the list out and
            // back in with the new profile's settings, from the top, as the
            // other tabs do; the bar stays put.
            .id(snapshot.id)
            .v2ProfileSwitchContent()
        }
        .sheet(isPresented: $showProfileManager) {
            ProfilePickerSheet()
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        .sheet(item: $connectionSetupSeed, onDismiss: {
            if let owner = pendingAddressOwner {
                pendingAddressOwner = nil
                addressOwner = owner
                return
            }
            guard pendingAppliedNotice else { return }
            pendingAppliedNotice = false
            appliedConnectionNotice = true
        }) { seed in
            ConnectionSetupView(
                initialDestination: .currentConnection,
                initialDraft: ConnectionSetupDraft(
                    existingServerURL: seed.url,
                    username: seed.username,
                    password: seed.password
                ),
                // The probe may reuse this same-origin service token; the
                // wizard re-verifies the origin itself before sending it and
                // never displays, edits, or persists it.
                initialCloudflareAccess: seed.cloudflareAccess,
                initialCloudflareOriginURL: seed.url,
                onComplete: { result in
                    // Reload the saved state at apply time: the plan must
                    // decide against what exists NOW, not what existed when
                    // the sheet was seeded.
                    let plan = ConnectionSetupApplication.plan(
                        result: result,
                        currentDashboardURL: seed.url,
                        savedCredentials: appState.savedCredentialsForDashboard(at: seed.url),
                        savedCloudflareAccess: appState.dashboardScopedCloudflareAccess(for: seed.url)
                    )
                    switch plan.perform(appState: appState) {
                    case .applied:
                        pendingAppliedNotice = !plan.isEmpty
                    case .addressBelongsToDashboard(let label):
                        pendingAddressOwner = label
                    }
                },
                // Sign In Again (a test that found browser sign-in for this
                // dashboard) signs in and reconnects through the same
                // explicit activation as Repair.
                onRepair: appState.connectionRepairActivationHandler()
            )
            .environmentObject(appState)
        }
        .alert("Settings applied", isPresented: $appliedConnectionNotice) {
            Button("OK", role: .cancel) {}
        } message: {
            // Only a connected session "stays connected".
            Text(appState.isConnected
                 ? AppLocalization.string("Saved for your next reconnect. Your current session stays connected.", table: .settings)
                 : AppLocalization.string("Saved for your next reconnect.", table: .settings))
        }
        .alert("Settings not applied", isPresented: Binding(
            get: { addressOwner != nil },
            set: { if !$0 { addressOwner = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(AppLocalization.string("This address is your saved dashboard “\(addressOwner ?? "")”. Switch to it from your dashboards instead.", table: .settings))
        }
        // Asked again on every visit and dashboard switch: the connect-time
        // check can miss (the dashboard was still loading), and the plugin
        // may have been updated since, which should clear the notice.
        .task(id: appState.activeDashboardID) {
            await appState.refreshNotifierPluginStatus()
        }
    }

    private var searching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Settings home's groups and their footnote.
    @ViewBuilder
    private var homeContent: some View {
        if appState.notifierPlugin.needsAttention {
            NotifierPluginUpdateNotice(status: appState.notifierPlugin, dashboardLabel: notifierDashboardLabel, onlyDashboardLeft: appState.notifierPluginOnlyDashboardLeft) {
                Haptics.selection()
                path.append(.conduitPlugin)
            }
        }
        // Each group is a view of its own, filled from the rows
        // built below: the whole list as one nested view type
        // overflowed the main thread's stack on iOS 18 while
        // the runtime worked out that type (build 264).
        ForEach(homeGroups) { group in
            if v2Layout {
                V2SettingsHomeGroupCard(group: group, perform: perform).equatable()
            } else {
                SettingsHomeGroupSection(group: group, perform: perform)
            }
        }
        Text(AppLocalization.string("Each page says who its settings are for: this profile, every profile on this Hermes, or only this device. Sync across devices shares your preferences with your other devices.", table: .settings))
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, v2Layout ? 16 : 10)
            .padding(.top, v2Layout ? -12 : 2)
    }

    /// What Settings search looks through (home's rows, the cards on the
    /// pages home lists, and the config pages' fields), built once for
    /// what they're made of: the language, the dashboard and profile,
    /// home's rows and the kept config schema. A keystroke or an unrelated
    /// publish reuses them (issue 4581).
    private var searchIndex: SettingsSearch.Index {
        let groups = homeGroups
        let schema = appState.keptAnswer(AppState.KeptRoute.configSchema)
        let rows = groups.flatMap { group in group.rows.map { [group.title, $0.id, $0.title, $0.detail].joined(separator: "\u{1F}") } }
        let key = [
            "\(appLanguage.selection)", appState.activeDashboardID?.uuidString ?? "", appState.activeProfile,
            // What a result's scope says.
            appState.profileDisplayName(appState.activeProfile), "\(appState.sharesSyncedPreferences)",
            // What the schema says, read with it: a changed answer builds
            // the index again, the same one read again doesn't.
            SettingsSearch.schemaFingerprint(schema),
        ] + rows
        return searchIndexCache.index(for: key.joined(separator: "\u{1E}")) { searchResults(groups, schema: schema.map(ProfileConfigSchema.init(json:))) }
    }

    private func searchResults(_ groups: [SettingsHomeGroup], schema keptSchema: ProfileConfigSchema?) -> [SettingsSearch.Result] {
        var pageTitles: [SettingsDestination: String] = [:]
        var results: [SettingsSearch.Result] = []
        var scopes: [SettingsDestination: SettingsScopes] = [:]
        let profileName = appState.profileDisplayName(appState.activeProfile)
        let syncs = appState.sharesSyncedPreferences
        for group in groups {
            for row in group.rows {
                var page: SettingsDestination?
                if case .open(let destination) = row.action {
                    page = destination
                    if pageTitles[destination] == nil { pageTitles[destination] = row.title }
                    if scopes[destination] == nil { scopes[destination] = SettingsScopes(destination, profileName: profileName, syncs: syncs) }
                }
                // A page whose settings differ leaves it to each of them.
                let pageScopes = page.flatMap { scopes[$0] }
                let rowScope = pageScopes.flatMap { $0.isUniform ? $0.label($0.page) : nil }
                results.append(SettingsSearch.Result(id: "home:" + row.id, label: row.title, place: [group.title], page: page, homeRow: row.id, anchors: [], words: [row.detail], scope: rowScope))
            }
        }
        // A section the page doesn't draw (Guests without the guests plugin) isn't found by search.
        var hidden: Set<SettingsSearch.Words> = appState.canShareWithGuests ? [] : [.key("Guests", .rooms)]
        // Nor is Gmail on a Mac.
        if !GmailAppLink.isAvailable() { hidden.insert(.key("Gmail", .settings)) }
        results += SettingsSearch.cardResults(pageTitles: pageTitles, scopes: scopes, excluding: hidden)
        // The config pages, built from their fields.
        // Only the fields this Hermes has: its pages leave the others out.
        let schema = keptSchema ?? ProfileConfigSchema()
        func fields(_ page: SettingsDestination, _ sections: [SettingsSearch.FieldCard]) {
            guard let pageTitle = pageTitles[page] else { return }
            results += SettingsSearch.fieldResults(page: page, pageTitle: pageTitle, sections: SettingsSearch.shown(sections, schema: schema), scope: SettingsScope.profile.label(profileName: profileName))
        }
        func cards(_ sections: [ProfileSettingSection]) -> [SettingsSearch.FieldCard] {
            sections.map { SettingsSearch.FieldCard(title: $0.title, fields: $0.fields) }
        }
        fields(.model, [SettingsSearch.FieldCard(title: AppLocalization.string("Speed & limits", table: .settings), fields: SettingsView.modelFields)])
        fields(.chat, [SettingsSearch.FieldCard(title: AppLocalization.string("Hermes"), fields: ChatSettingsDetail.fields, extraChoices: ["display.personality": ChatSettingsDetail.builtInPersonalities])])
        fields(.workspace, cards(SettingsView.workspaceSections))
        fields(.memory, cards(SettingsView.memorySections))
        fields(.advanced, cards(SettingsView.advancedSections))
        return results
    }

    /// Opens a Settings search result: a home row does what its tap does; a
    /// setting opens its page, landing on it.
    private func openResult(_ result: SettingsSearch.Result) {
        searchFocused = false
        if let homeRow = result.homeRow, let row = homeGroups.flatMap(\.rows).first(where: { $0.id == homeRow }) {
            perform(row.action)
            return
        }
        guard let page = result.page else { return }
        landing = result.anchors.isEmpty ? nil : SettingsLanding(page: page, anchors: result.anchors)
        path.append(page)
    }

    private func openConnectionSetup() {
        let seedURL = currentDashboardURL
        let saved = appState.savedCredentialsForDashboard(at: seedURL)
        let seeded = ConnectionSetupSeeding.wizardCredentials(for: seedURL, saved: saved)
        connectionSetupSeed = ConnectionSetupSeed(
            url: seedURL,
            username: seeded?.username ?? "",
            password: seeded?.password ?? "",
            cloudflareAccess: appState.dashboardScopedCloudflareAccess(for: seedURL)
        )
    }

    private var syncedPreferencesDetail: String {
        appState.syncedPreferences.isEnabled
            ? AppLocalization.string("On: shared with your other devices", table: .settings)
            : AppLocalization.string("Share preferences with your other devices", table: .settings)
    }

    /// Settings home's groups, the same in both layouts and on the desktop
    /// (docs/FEATURE_MAP.md, Settings home): talking to Hermes, how this
    /// profile's Hermes works, what it can see and do, people, this app,
    /// and the server with help. Home holds links only.
    private var homeGroups: [SettingsHomeGroup] {
        var talk = [
            SettingsHomeRow(.open(.chat), icon: "bubble.left.and.bubble.right", title: AppLocalization.string("Chat"), detail: AppLocalization.string("Response behavior, visibility, and timezone", table: .settings)),
            SettingsHomeRow(.open(.voice), icon: "mic.and.signal.meter", title: AppLocalization.string("Voice"), detail: AppLocalization.string("Voice mode, who listens and speaks, Read Aloud, calls", table: .settings)),
        ]
        if appState.settingsListsPluginPage(appState.supportsHermesCalls, capability: "hermes-calls") {
            talk.append(SettingsHomeRow(.open(.hermesCalls), icon: "phone.arrow.down.left", title: AppLocalization.string("Calls from Hermes"), detail: AppLocalization.string("When Hermes may phone you", table: .settings), identifier: "settings.hermes-calls"))
        }
        talk.append(SettingsHomeRow(.open(.carPlayWatch), icon: "car", title: AppLocalization.string("CarPlay & Watch", table: .settings), detail: AppLocalization.string("CarPlay, Apple Watch and Siri calls", table: .settings), identifier: "settings.carplay-watch"))
        let works = [
            SettingsHomeRow(.open(.model), icon: "cpu", title: AppLocalization.string("Models & providers", table: .settings), detail: AppLocalization.string("Default model, reasoning, and providers", table: .settings)),
            SettingsHomeRow(.open(.profile), icon: "person.crop.circle", title: AppLocalization.string("Edit profile", table: .settings), detail: AppLocalization.string("Profile-specific preferences", table: .settings)),
            SettingsHomeRow(.open(.memory), icon: "brain.head.profile", title: AppLocalization.string("Memory & delegation", table: .settings), detail: AppLocalization.string("Memory, compression, and child agents", table: .settings)),
            SettingsHomeRow(.open(.capabilities), icon: "puzzlepiece.extension", title: AppLocalization.string("Skills & tools"), detail: AppLocalization.string("Skills, tools, connectors, and plugins", table: .settings), identifier: "settings.skills-tools"),
            SettingsHomeRow(.open(.workspace), icon: "checkmark.shield", title: AppLocalization.string("Approvals & safety", table: .settings), detail: AppLocalization.string("Working directory, approvals, and privacy", table: .settings)),
            SettingsHomeRow(.open(.credentialVault), icon: "key", title: AppLocalization.string("Passwords & logins"), detail: AppLocalization.string("Logins, cards and password managers Hermes signs in with", table: .settings), identifier: "settings.vault"),
            SettingsHomeRow(.open(.advanced), icon: "wrench.and.screwdriver", title: AppLocalization.string("Advanced"), detail: AppLocalization.string("Turn limits, terminal, and tool output", table: .settings)),
        ]
        var sees: [SettingsHomeRow] = []
        // Where the plugin serves Pulse (AppState+Pulse.swift).
        if appState.settingsListsPluginPage(appState.showsPulseSettings, capability: PulseClient.capability) {
            sees.append(SettingsHomeRow(.open(.pulse), icon: "waveform.path.ecg", title: AppLocalization.string("Pulse (beta)"), detail: AppLocalization.string("What Hermes would bring up on its own", table: .settings), identifier: "settings.pulse"))
        }
        sees += deviceRows
        sees.append(SettingsHomeRow(.open(.screenQuestion), icon: "camera.viewfinder", title: AppLocalization.string("Ask Hermes About Screen"), detail: AppLocalization.string("Action Button shortcut for screenshots", table: .settings), identifier: "settings.screen-question"))
        var people: [SettingsHomeRow] = []
        // Multiplayer also holds Guests and Shared with you, so a guest-only dashboard still reaches Join as guest.
        if appState.settingsListsPluginPage(appState.canLinkRooms || appState.canShareWithGuests || guestApp.hasAccess,
                                            capability: RoomLinksClient.capability) {
            people.append(SettingsHomeRow(.open(.people), icon: "person.2", title: AppLocalization.string("Multiplayer"), detail: AppLocalization.string("Rooms with other people's agents", table: .settings), identifier: "settings.people"))
        }
        // Where the plugin keeps the bot directory (BotDirectory.swift).
        if appState.settingsListsPluginPage(appState.supportsBotDirectory, capability: BotDirectoryClient.capability) {
            people.append(SettingsHomeRow(.open(.botDirectory), icon: "person.2.badge.key", title: AppLocalization.string("Bot directory"), detail: AppLocalization.string("Who can find what your bots have", table: .settings), identifier: "settings.bot-directory"))
        }
        var groups = [
            SettingsHomeGroup(id: "talk", title: AppLocalization.string("Talk to Hermes", table: .settings), symbol: "waveform", tint: .conduitAccent, rows: talk),
            SettingsHomeGroup(id: "hermes", title: AppLocalization.string("How Hermes works", table: .settings), symbol: "gearshape.2", tint: .conduitAura, rows: works),
            SettingsHomeGroup(id: "sees", title: AppLocalization.string("What Hermes can see & do", table: .settings), symbol: "eye", tint: .conduitAura, rows: sees),
        ]
        if !people.isEmpty {
            groups.append(SettingsHomeGroup(id: "people", title: AppLocalization.string("People"), symbol: "person.2", tint: .conduitAura, rows: people))
        }
        groups.append(SettingsHomeGroup(id: "app", title: AppLocalization.string("This app", table: .settings), symbol: "slider.horizontal.3", tint: .conduitAccent, rows: [
            SettingsHomeRow(.profiles, icon: "person.2.crop.square.stack", title: AppLocalization.string("Profiles"), detail: AppLocalization.string("Rename, reorder, or change profile photos", table: .settings), identifier: "settings.profiles"),
            SettingsHomeRow(.open(.appearance), icon: "circle.lefthalf.filled", title: AppLocalization.string("Appearance"), detail: AppLocalization.string("Theme and interface preferences", table: .settings), identifier: "settings.appearance"),
            SettingsHomeRow(.open(.notifications), icon: "bell", title: AppLocalization.string("Notifications"), detail: AppLocalization.string("Delivery status and setup", table: .settings)),
            SettingsHomeRow(.open(.syncedPreferences), icon: "arrow.triangle.2.circlepath", title: AppLocalization.string("Sync across devices", table: .settings), detail: syncedPreferencesDetail, identifier: "settings.sync"),
        ]))
        groups.append(SettingsHomeGroup(id: "server", title: AppLocalization.string("Server & help", table: .settings), symbol: "server.rack", tint: .conduitAccent, rows: [
            SettingsHomeRow(
                .open(.gateway),
                icon: "dot.radiowaves.left.and.right",
                title: AppLocalization.string("Connection"),
                detail: v2ConnectionDetail,
                identifier: "settings.gateway",
                statusDot: appState.isConnected ? Color.green : (appState.showsRecoveringConnection ? Color.orange : Color.red)
            ),
            SettingsHomeRow(.open(.savedDashboards), icon: "server.rack", title: AppLocalization.string("Saved Dashboards"), detail: savedDashboardsDetail, identifier: "settings.saved-dashboards"),
            SettingsHomeRow(.connectionSetup, icon: "checkmark.circle", title: AppLocalization.string("Connection Setup"), detail: AppLocalization.string("Test, troubleshoot, or change your connection", table: .settings), identifier: "settings.connection-setup"),
            SettingsHomeRow(.open(.conduitPlugin), icon: "puzzlepiece.extension", title: AppLocalization.string("Conduit plugin"), detail: NotifierPluginSummary.detail(appState.notifierPlugin, update: appState.activeNotifierPluginUpdate), identifier: "settings.conduit-plugin"),
            SettingsHomeRow(.open(.usage), icon: "chart.bar", title: AppLocalization.string("Usage", table: .settings), detail: AppLocalization.string("Tokens, cost, and provider quota", table: .settings), identifier: "settings.usage"),
            SettingsHomeRow(.open(.about), icon: "shield", title: AppLocalization.string("Help & privacy"), detail: AppLocalization.string("App information and data handling", table: .settings)),
            SettingsHomeRow(.open(.conduitDesktop), icon: "desktopcomputer", title: ConduitDesktopText.title, detail: ConduitDesktopText.platforms, identifier: "settings.conduit-desktop"),
        ]))
        return groups
    }

    /// The pages for what this iPhone shares with Hermes, each shown once
    /// the feature is available here.
    private var deviceRows: [SettingsHomeRow] {
        var rows: [SettingsHomeRow] = []
        if appState.settingsListsPluginPage(appState.showsHealthSettings, capability: AppState.healthSyncCapability) {
            rows.append(SettingsHomeRow(.open(.health), icon: "heart.text.square", title: AppLocalization.string("Health"), detail: AppLocalization.string("Share Apple Health data with Hermes", table: .settings), identifier: "settings.health"))
        }
        if appState.settingsListsPluginPage(appState.showsLocationSettings, capability: LocationSharingController.capability) {
            rows.append(SettingsHomeRow(.open(.location), icon: "location", title: AppLocalization.string("Location"), detail: AppLocalization.string("Share where you are with Hermes", table: .settings), identifier: "settings.location"))
        }
        if appState.settingsListsPluginPage(appState.showsPhoneSettings, capability: AppState.phoneSyncCapability) {
            rows.append(SettingsHomeRow(.open(.phone), icon: "calendar", title: AppLocalization.string("Calendar & phone"), detail: AppLocalization.string("Share your calendar, reminders, Focus and phone status with Hermes", table: .settings), identifier: "settings.phone"))
        }
        if appState.settingsListsPluginPage(appState.showsShortcutInboxSettings, capability: AppState.shortcutInboxCapability) {
            rows.append(SettingsHomeRow(.open(.shortcutInbox), icon: "tray.full", title: AppLocalization.string("Shortcuts inbox"), detail: AppLocalization.string("What your automations logged for Hermes", table: .settings), identifier: "settings.shortcut-inbox"))
        }
        return rows
    }

    /// What a row's tap does.
    private func perform(_ action: SettingsHomeRow.Action) {
        switch action {
        case .open(let destination): path.append(destination)
        case .profiles: showProfileManager = true
        case .connectionSetup: openConnectionSetup()
        }
    }
    /// The Connection row's second line: the state in a word, and the host.
    private var v2ConnectionDetail: String {
        let state = appState.isConnected
            ? AppLocalization.string("Connected")
            : (appState.showsRecoveringConnection ? AppLocalization.string("Connecting…") : AppLocalization.string("Not connected"))
        guard let server = snapshot.server, !server.isEmpty else { return state }
        let host = URL(string: server)?.host ?? server
        return "\(state) · \(host)"
    }

    /// The active dashboard's name when several are saved, so the update
    /// notice says which host to update.
    private var notifierDashboardLabel: String? {
        let registry = appState.savedDashboardRegistry
        return registry.dashboards.count > 1 ? registry.activeDashboardLabel : nil
    }

    /// The active connection's address — the live connection when one exists,
    /// else the last configured dashboard. Seeding reads it; applying a
    /// tested result never writes to the live session itself.
    private var currentDashboardURL: String {
        appState.connection?.baseUrl ?? appState.lastDashboardURL
    }

    /// Saved Dashboards row detail: the active dashboard's label plus how
    /// many dashboards are saved.
    private var savedDashboardsDetail: String {
        let registry = appState.savedDashboardRegistry
        guard !registry.dashboards.isEmpty else {
            return AppLocalization.string("Add your first Hermes dashboard", table: .settings)
        }
        let activeLabel = registry.activeDashboardLabel
        let count = AppLocalization.string("\(registry.dashboards.count) dashboards", table: .settings)
        return activeLabel.map { "\($0) · \(count)" } ?? count
    }

    private var profileDisplayName: String {
        appState.profileDisplayName(snapshot.profile)
    }
}

/// One row on Settings home: a page it opens, or a sheet.
private struct SettingsHomeRow: Identifiable, Equatable {
    enum Action: Hashable {
        case open(SettingsDestination)
        case profiles
        case connectionSetup
    }

    let action: Action
    let icon: String
    let title: String
    let detail: String
    var identifier = ""
    var statusDot: Color?

    init(_ action: Action, icon: String, title: String, detail: String, identifier: String = "", statusDot: Color? = nil) {
        self.action = action
        self.icon = icon
        self.title = title
        self.detail = detail
        self.identifier = identifier
        self.statusDot = statusDot
    }

    var id: String { "\(icon)|\(title)" }
}

/// A named group of rows on Settings home.
private struct SettingsHomeGroup: Identifiable, Equatable {
    let id: String
    let title: String
    let symbol: String
    var tint: Color = .conduitAccent
    let rows: [SettingsHomeRow]
}

/// A V2 group: its name over one card of rows, with a hairline above every
/// row but the first. It draws again only when its rows change: Settings
/// home rebuilds every group on each AppState update, and a closure never
/// compares equal, so each card redrew with it (#828). `perform` reads
/// only state boxes and AppState, so an earlier copy acts the same.
private struct V2SettingsHomeGroupCard: View, Equatable {
    let group: SettingsHomeGroup
    @EqualityIgnored var perform: (SettingsHomeRow.Action) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionHeader(title: group.title, symbol: group.symbol, tint: group.tint)
            VStack(spacing: 0) {
                ForEach(Array(group.rows.enumerated()), id: \.element.id) { index, row in
                    Button {
                        Haptics.selection()
                        perform(row.action)
                    } label: {
                        V2SettingsHomeRowLabel(row: row, first: index == 0)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(row.identifier)
                }
            }
            .settingsCard()
        }
    }
}

/// A row in a V2 group: the gold glyph, the name over a short detail,
/// a chevron, and a hairline above every row but the first, from the
/// text column.
private struct V2SettingsHomeRowLabel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let row: SettingsHomeRow
    let first: Bool

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: row.icon)
                .scaledFont(.body.weight(.medium))
                .conduitFixedGlyph()
                .foregroundStyle(Color.conduitAccent)
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .scaledFont(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                HStack(spacing: 5) {
                    if let statusDot = row.statusDot {
                        Circle().fill(statusDot).frame(width: 7, height: 7).accessibilityHidden(true)
                    }
                    Text(row.detail)
                        .scaledFont(.subheadline)
                        .foregroundStyle(Color.primary.opacity(0.58))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.conduitTertiary)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .overlay(alignment: .top) {
            if !first { V2RowDivider(leadingInset: 56) }
        }
    }
}

/// A classic-layout group: a settings section of rows.
private struct SettingsHomeGroupSection: View {
    let group: SettingsHomeGroup
    let perform: (SettingsHomeRow.Action) -> Void

    var body: some View {
        ConduitSettingsSection(title: group.title, symbol: group.symbol, tint: group.tint) {
            ForEach(group.rows) { row in
                Button {
                    Haptics.selection()
                    perform(row.action)
                } label: {
                    SettingsHomeRowLabel(row: row)
                }
                .buttonStyle(.plain)
                .accessibilityHint(row.detail)
                .accessibilityIdentifier(row.identifier)
            }
        }
    }
}

private struct SettingsHomeRowLabel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let row: SettingsHomeRow

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: row.icon).scaledFont(.subheadline.weight(.semibold)).conduitFixedGlyph().foregroundStyle(.conduitAccent).frame(width: 25).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).scaledFont(.subheadline.weight(.semibold))
                HStack(spacing: 5) {
                    if let statusDot = row.statusDot {
                        Circle().fill(statusDot).frame(width: 7, height: 7).accessibilityHidden(true)
                    }
                    Text(row.detail).scaledFont(.caption).foregroundStyle(.secondary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right").scaledFont(.caption.weight(.semibold)).foregroundStyle(.conduitTertiary).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }
}

private struct ProfileSettingsDetail: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let profile: String
    let displayName: String
    @EnvironmentObject private var appState: AppState
    @State private var name: String
    /// The name the field last showed: Save writes nothing until it's edited.
    @State private var seeded: String
    @State private var didSave = false
    @State private var isSaving = false
    @State private var saveError: String?

    init(profile: String, displayName: String) {
        self.profile = profile
        self.displayName = displayName
        _name = State(initialValue: displayName)
        _seeded = State(initialValue: displayName)
    }

    var body: some View {
        SettingsDetailContainer(saysScope: true) {
            ConduitSettingsSection(title: AppLocalization.string("Active profile", table: .settings), symbol: "person.crop.circle.fill", tint: .conduitAccent) {
                SettingsMetricRow(label: AppLocalization.string("Profile"), value: currentDisplayName)
                Text("Choose a different profile from the session drawer. Chat, model, workspace, and memory preferences on the other settings pages follow that profile.")
                    .scaledFont(.footnote).foregroundStyle(.secondary)
            }
            ConduitSettingsSection(title: namedOnDevice ? AppLocalization.string("On this device", table: .settings) : AppLocalization.string("Name"), symbol: "pencil", tint: .conduitAccent) {
                Text("Display name").scaledFont(.subheadline.weight(.semibold))
                SettingsScopeLine(namedOnDevice ? .profileOnDevice : .profile)
                TextField("Hermes", text: $name)
                    .textInputAutocapitalization(.words)
                    // What's typed mid-save would be replaced by the saved name.
                    .disabled(isSaving)
                    .padding(10)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                Text(BotManagement.isDefaultProfile(profile)
                     ? AppLocalization.string("This only changes how the default profile is named in Conduit. Hermes itself still uses the default profile.", table: .settings)
                     : namedOnDevice
                        ? AppLocalization.string("This only changes how the profile is named in Conduit.", table: .settings)
                        : AppLocalization.string("Chats and settings stay with the profile. Bots and Hermes Desktop show the new name too.", table: .settings))
                    .scaledFont(.footnote).foregroundStyle(.secondary)
                if let saveError {
                    Text(saveError).scaledFont(.footnote).foregroundStyle(.red)
                }
                Button(didSave ? AppLocalization.string("Saved") : AppLocalization.string("Save display name", table: .settings)) {
                    save()
                }
                    .buttonStyle(.settingsPrimary)
                    .disabled(isSaving)
            }
            // The profile's SOUL.md, on the page Edit Bot opens too.
            ProfilePersonalitySection(profile: profile)
        }
        .navigationTitle("Profile")
        // A rename elsewhere (Edit Bot, the Profiles sheet) shows here
        // unless the field is being edited.
        .onAppear(perform: followCurrentName)
        .onChange(of: currentDisplayName) { _, _ in followCurrentName() }
        .onChange(of: name) { _, _ in if name != seeded { didSave = false } }
    }

    private func followCurrentName() {
        guard name == seeded else { return }
        name = currentDisplayName
        seeded = currentDisplayName
    }

    private var currentDisplayName: String {
        appState.profileDisplayName(profile)
    }

    /// The main profile's name is Conduit's own; any other profile's is its
    /// bot title on Hermes, unless the gateway has no bot looks.
    private var namedOnDevice: Bool {
        BotManagement.isDefaultProfile(profile) || !appState.profilePhotosLiveOnHermes
    }

    private func save() {
        guard name.trimmingCharacters(in: .whitespacesAndNewlines)
                != seeded.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        isSaving = true
        saveError = nil
        Task { @MainActor in
            saveError = await appState.renameProfile(profile, to: name)
            isSaving = false
            // A failed save keeps what was typed, to try again.
            guard saveError == nil else { return }
            name = appState.profileDisplayName(profile)
            seeded = name
            didSave = true
        }
    }
}

struct ChatSettingsDetail: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let busyInputMode: BusyInputMode
    let persistBusyInputMode: (BusyInputMode) async -> Bool
    let chatResumeBehavior: ChatResumeBehavior
    let persistChatResumeBehavior: (ChatResumeBehavior) -> Void
    let chatReturnSurface: ChatReturnSurface
    let persistChatReturnSurface: (ChatReturnSurface) -> Void
    let load: ([String]) async -> [String: ProfileSettingValue]
    var keptValues: (([String]) -> [String: ProfileSettingValue]?)? = nil
    let save: (String, ProfileSettingValue) async -> Bool
    let loadOptions: () async -> ProfileConfigOptions
    var keptOptions: () -> ProfileConfigOptions? = { nil }
    var loadSchema: (() async -> ProfileConfigSchema)? = nil
    var keptSchema: (() -> ProfileConfigSchema?)? = nil
    @State private var options: ProfileConfigOptions?

    var body: some View {
        ProfileConfigSettingsPage(
            title: AppLocalization.string("Chat"),
            subtitle: "",
            fields: Self.fields,
            load: load,
            keptValues: keptValues,
            save: save,
            optionOverrides: ["display.personality": [""] + Self.builtInPersonalities + shownOptions.personalities],
            fieldsHeader: AppLocalization.string("Hermes"),
            leadingSection: AnyView(
                VStack(spacing: 24) {
                    ChatReturnBehaviorSettings(
                        initialBehavior: chatResumeBehavior,
                        persistBehavior: persistChatResumeBehavior,
                        initialSurface: chatReturnSurface,
                        persistSurface: persistChatReturnSurface
                    )
                    ResponseBehaviorSettings(initialMode: busyInputMode, save: persistBusyInputMode)
                }
            ),
            trailingSection: AnyView(
                VStack(spacing: 24) {
                    ChatTextSizeSettings()
                    ChatFontStyleSettings()
                    ReplyStartSettings()
                    if GmailAppLink.isAvailable() { GmailLinkSettings() }
                    ComposerReturnKeySettings()
                    AttachmentLimitSettings()
                    ChatTakeoverSettings()
                    StepSummarySettings()
                    ReplySpeedSettings()
                    CronReportSettings()
                    PredictiveSettingsSection()
                    DeviceHapticsSettings()
                }
            ),
            loadSchema: loadSchema,
            keptSchema: keptSchema
        )
        .task { options = await loadOptions() }
    }

    /// Hermes' choices, else the ones it gave last time, kept on the phone.
    private var shownOptions: ProfileConfigOptions { options ?? keptOptions() ?? ProfileConfigOptions() }

    /// Hermes' own personalities, offered before it has said which it has
    /// (Settings search finds Personality by them too).
    static let builtInPersonalities = ["helpful", "concise", "technical", "creative", "teacher", "kawaii", "catgirl", "pirate", "shakespeare", "surfer", "noir", "uwu", "philosopher", "hype"]

    static var fields: [ProfileSettingField] { [
        .init(key: "display.personality", label: AppLocalization.string("Personality"), help: AppLocalization.string("Default response style for new conversations.", table: .settings), control: .options([], defaultValue: "")),
        .init(key: ProfileTimeZone.configKey, label: AppLocalization.string("Timezone", table: .settings), help: AppLocalization.string("Used for dates, reminders, and scheduled work.", table: .settings), control: .timeZone),
        .init(key: ReasoningDisplayMode.settingKey, label: AppLocalization.string("Thinking (setting)"), help: AppLocalization.string("Show puts Hermes' thinking in every chat. On request hides it, with Show thinking in a run's menu and a reply's ⋯. Off hides it everywhere.", table: .settings), control: .labeledOptions([(value: ReasoningDisplayMode.show.rawValue, label: AppLocalization.string("Show in every chat", table: .settings)), (value: ReasoningDisplayMode.onRequest.rawValue, label: AppLocalization.string("On request", table: .settings)), (value: ReasoningDisplayMode.off.rawValue, label: AppLocalization.string("Off"))], defaultValue: ReasoningDisplayMode.show.rawValue)),
        .init(key: ThinkingOpenMode.configKey, label: AppLocalization.string("Open thinking", table: .settings), help: AppLocalization.string("Always keeps Hermes' thinking open. While running opens the thinking of the turn Hermes is on; with One step at a time it opens only the thought Hermes is thinking now. When I open them keeps it folded until you open it. Tool cards follow Open tool cards.", table: .settings), control: .labeledOptions([(value: ThinkingOpenMode.always.rawValue, label: AppLocalization.string("Always")), (value: ThinkingOpenMode.running.rawValue, label: AppLocalization.string("While running", table: .settings)), (value: ThinkingOpenMode.never.rawValue, label: AppLocalization.string("When I open them", table: .settings))], defaultValue: ThinkingOpenMode.never.rawValue)),
        .init(key: "display.tool_progress", label: AppLocalization.string("Tool cards", table: .settings), help: AppLocalization.string("Show tool calls and expandable details in conversations.", table: .settings), control: .textToggle(onValue: "all", offValue: "off", defaultValue: true)),
        .init(key: ToolCardsOpenMode.settingKey, label: AppLocalization.string("Open tool cards", table: .settings), help: AppLocalization.string("Always keeps steps and tool details open. While running opens the run Hermes is working on; with One step at a time it opens only the tool card Hermes is on now. When I open them keeps steps folded until you open them.", table: .settings), control: .labeledOptions([(value: ToolCardsOpenMode.always.rawValue, label: AppLocalization.string("Always")), (value: ToolCardsOpenMode.running.rawValue, label: AppLocalization.string("While running", table: .settings)), (value: ToolCardsOpenMode.never.rawValue, label: AppLocalization.string("When I open them", table: .settings))], defaultValue: ToolCardsOpenMode.running.rawValue)),
        .init(key: RunningScope.configKey, label: AppLocalization.string("While running", table: .settings), help: AppLocalization.string("One step at a time opens only the step Hermes is on — its thinking or the tool it's running — and folds it as the next step starts. Whole turn keeps what While running opened open until the reply is done. Applies when Open thinking or Open tool cards is While running.", table: .settings), control: .labeledOptions([(value: RunningScope.step.rawValue, label: AppLocalization.string("One step at a time", table: .settings)), (value: RunningScope.turn.rawValue, label: AppLocalization.string("Whole turn", table: .settings))], defaultValue: RunningScope.turn.rawValue)),
        .init(key: ProfileDisplayPreferences.foldNotesConfigKey, label: AppLocalization.string("Fold progress notes", table: .settings), help: AppLocalization.string("Folds what Hermes says while it works, with its steps, into one row that shows how long it worked. The reply stays out. Open tool cards decides when the row opens.", table: .settings), control: .toggle(defaultValue: false)),
        .init(key: ProfileDisplayPreferences.proactiveBoardsConfigKey, label: AppLocalization.string("Proactive boards", table: .settings), help: AppLocalization.string("Hermes draws a board or a diagram without being asked when a picture makes an answer easier to understand, like how a system fits together or the steps of a process. The explanation stays in its reply. Off, it draws only when you ask or an answer would be hard to read without one. Needs a Conduit plugin update.", table: .settings), control: .toggle(defaultValue: false)),
        .init(key: ProfileDisplayPreferences.wholeRepliesConfigKey, label: AppLocalization.string("Read finished replies in full", table: .settings), help: AppLocalization.string("On, VoiceOver reads each finished reply. Off, it only says that the reply is ready.", table: .settings), control: .toggle(defaultValue: true)),
        .init(key: "display.memory_notifications", label: AppLocalization.string("Self-improvement updates", table: .settings), help: AppLocalization.string("Choose whether Conduit follows Hermes, always shows, or never shows maintenance updates.", table: .settings), control: .labeledOptions([(value: "default", label: AppLocalization.string("Use Hermes default", table: .settings)), (value: "on", label: AppLocalization.string("Always show", table: .settings)), (value: "off", label: AppLocalization.string("Never show", table: .settings))], defaultValue: "default")),
        .init(key: "agent.image_input_mode", label: AppLocalization.string("Image attachments", table: .settings), help: AppLocalization.string("How Hermes supplies images to a model.", table: .settings), control: .options(["auto", "native", "text"], defaultValue: "auto")),
        .init(key: "sessions.auto_archive", label: AppLocalization.string("Auto-archive stale chats", table: .settings), help: AppLocalization.string("Archive chats nobody has touched for a while. Pinned chats stay, and nothing is deleted.", table: .settings), control: .toggle(defaultValue: false), requiresSchema: true),
        .init(key: "sessions.auto_archive_days", label: AppLocalization.string("Archive after (days)", table: .settings), help: AppLocalization.string("Days without activity before a chat is archived.", table: .settings), control: .number(defaultValue: 3), requiresSchema: true),
    ]
    }
}

/// Chat text-size preference (issue #85). Stored in UserDefaults via
/// @AppStorage with the same lifetime as ComposerReturnKey — never part of
/// the Hermes profile configuration, and shared only by Sync across
/// devices. A five-position stepped slider: the change
/// is live (the visible transcript re-renders as the slider moves), there
/// is no Save button, and `Default` keeps today's appearance.
private struct ChatTextSizeSettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @AppStorage(ChatTypography.preferenceKey) private var chatTextSizeRaw = ChatTypography.defaultSize.rawValue

    private var selected: ChatTextSize {
        ChatTypography.resolve(rawValue: chatTextSizeRaw)
    }

    var body: some View {
        ConduitSettingsSection(
            title: AppLocalization.string("Chat text size"),
            symbol: "textformat.size",
            tint: .conduitAura
        ) {
            Text(AppLocalization.string("Conversation text only: messages, lists, tables and code, and the words you type or have waiting. Buttons, timestamps and the rest of the interface keep their size, and iOS Dynamic Type still applies on top.", table: .settings))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    // Fixed size: the slider's small and large ends.
                    Text("A")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Spacer()
                    // Fixed size: the slider's small and large ends.
                    Text("A")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Slider(
                    value: Binding(
                        get: { Double(selected.rawValue) },
                        set: { chatTextSizeRaw = Int($0.rounded()) }
                    ),
                    in: 0...Double(ChatTextSize.allCases.count - 1),
                    step: 1
                )
                .tint(.conduitAccent)
                .accessibilityLabel("Chat text size")
                .accessibilityValue(selected.displayName)
                .accessibilityHint("Five steps from smallest to largest. Applies to conversation text immediately.")
                Text(selected.displayName)
                    .scaledFont(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }
}

/// The typeface of conversation text: Apple's system designs, so Dynamic
/// Type and every language keep working. Code stays monospaced and the
/// interface stays in the system font.
private struct ChatFontStyleSettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @AppStorage(ChatTypography.fontStylePreferenceKey) private var styleRaw = ChatFontStyle.standard.rawValue

    private var selected: ChatFontStyle {
        ChatTypography.resolveStyle(rawValue: styleRaw)
    }

    var body: some View {
        ConduitSettingsSection(
            title: AppLocalization.string("Chat text style"),
            symbol: "textformat",
            tint: .conduitAura
        ) {
            Text("The typeface of messages in a chat. Code stays monospaced, and the rest of the interface keeps the system font.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Picker("Chat text style", selection: Binding(get: { selected }, set: {
                Haptics.selection()
                styleRaw = $0.rawValue
            })) {
                ForEach(ChatFontStyle.allCases, id: \.self) { style in
                    Text(verbatim: style.displayName).tag(style)
                }
            }
            .pickerStyle(.segmented)
            Text("Hermes replies like this.")
                .scaledFont(.body)
                .fontDesign(selected.fontDesign)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .conduitGlassSurface(cornerRadius: 14, tint: .clear)
        }
    }
}

/// Local, device-only composer input preference. Stored in UserDefaults via
/// @AppStorage; never part of the Hermes profile configuration.
private struct ComposerReturnKeySettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @AppStorage(ComposerReturnKey.preferenceKey) private var returnKeySends = ComposerReturnKey.sendsByDefault
    /// A Mac has no on-screen keyboard to mention, and starts with the
    /// preference on.
    private let onMac = ProcessInfo.processInfo.isiOSAppOnMac

    var body: some View {
        ConduitSettingsSection(
            title: AppLocalization.string("Keyboard"),
            symbol: "keyboard",
            tint: .conduitAura
        ) {
            Text("When on, Return sends and Shift-Return starts a new line.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Text(ComposerReturnKey.defaultFootnote(onMac: onMac))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            if !onMac {
                Text("Hardware keyboards only. The on-screen keyboard's Return key keeps inserting a new line.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
            Toggle("Return key sends", isOn: $returnKeySends)
                .tint(.conduitAccent)
                .accessibilityHint(onMac ? Text(verbatim: "") : Text("Applies to hardware keyboards only. The on-screen keyboard's Return key is unchanged."))
            // Issue 2219: ⌘Return and the rest of the shortcuts.
            Text("⌘Return always sends, whatever this setting says.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Button {
                showsShortcuts = true
            } label: {
                Label(AppLocalization.string("Keyboard Shortcuts", table: .settings), systemImage: "command")
            }
            .sheet(isPresented: $showsShortcuts) {
                KeyboardShortcutsSheet()
            }
        }
    }

    @State private var showsShortcuts = false
}

/// A reply longer than the screen stops at its start (#365), and an
/// unread chat opens there (ChatReplyStartPreference, TranscriptScroller).
private struct ReplyStartSettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @AppStorage(ChatReplyStartPreference.key) private var stopsAtStart = ChatReplyStartPreference.defaultOn

    var body: some View {
        ConduitSettingsSection(
            title: AppLocalization.string("Long replies", table: .settings),
            symbol: "arrow.up.to.line",
            tint: .conduitAura
        ) {
            Text("In a chat, your message moves to the top of the screen when you send, and the reply appears under it. A reply longer than the screen stops at its start, so you can read it from the top. The arrow button goes to its end.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Text("A chat with an unread reply also opens at the start of that reply.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Toggle("Stop at the start of long replies", isOn: $stopsAtStart)
                .tint(.conduitAccent)
                .accessibilityHint("When off, the chat follows each reply to its end as it arrives.")
        }
    }
}

/// Gmail conversations tapped in Conduit open in the Gmail app
/// (GmailAppLink). Kept on this device, off by default; no Mac has the app.
private struct GmailLinkSettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @AppStorage(GmailAppLink.preferenceKey) private var opensApp = false

    var body: some View {
        ConduitSettingsSection(
            title: AppLocalization.string("Gmail", table: .settings),
            symbol: "envelope",
            tint: .conduitAura
        ) {
            Text(AppLocalization.string("When you tap a link to a Gmail conversation, it opens in the Gmail app instead of your browser. The app has to be installed, and the link has to name the account. Some addresses copied from Gmail's website still open in the browser, because the app can't find the conversation from them. Other links open as usual, and copying a link still gives its web address.", table: .settings))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Toggle(AppLocalization.string("Open conversations in the Gmail app", table: .settings), isOn: $opensApp)
                .tint(.conduitAccent)
        }
    }
}

/// Device-only cap on files staged in the composer (#334). Mirrors Hermes
/// Desktop: 16 MB by default, up to the 256 MB the Hermes host accepts.
private struct AttachmentLimitSettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @AppStorage(AttachmentSizeLimit.preferenceKey) private var megabytes = AttachmentSizeLimit.defaultMegabytes

    var body: some View {
        ConduitSettingsSection(
            title: AppLocalization.string("Attachments", table: .settings),
            symbol: "paperclip",
            tint: .conduitAura
        ) {
            Text("Photos, videos and files larger than this are not attached.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            ConduitMenuPicker(
                value: megabytes,
                choices: AttachmentSizeLimit.choices.map { (id: $0, title: "\($0) MB") },
                onSelect: { megabytes = $0 }
            ) {
                Text("Maximum file size").foregroundStyle(.secondary)
            }
            if AttachmentSizeLimit.isRisky(megabytes: megabytes) {
                Label {
                    Text("Large files are held in memory while they upload. A high limit may make Conduit freeze or crash.")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            }
        }
    }
}

/// Device-only: take a chat over from Hermes Desktop or a terminal as soon
/// as a send is refused (#304), on until turned off (#1061). Off, the
/// composer offers a button instead; calls take over either way.
private struct ChatTakeoverSettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @AppStorage(ChatTakeoverPreference.automaticKey) private var automatic = ChatTakeoverPreference.automaticDefault

    var body: some View {
        ConduitSettingsSection(
            title: AppLocalization.string("Chats open on your computer", table: .settings),
            symbol: "desktopcomputer",
            tint: .conduitAura
        ) {
            Text("Hermes lets one app use a chat at a time. When a chat is open in Hermes Desktop or a terminal, Conduit takes it over when you send. Calls always take it over; turn this off to be asked first when you type.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Text("A reply running there always finishes first. If you go back to that app, reopen the chat there to see what you sent from Conduit.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Toggle("Take over automatically", isOn: $automatic)
                .tint(.conduitAccent)
                .accessibilityHint("Sending in a chat open in Hermes Desktop or a terminal takes it over without asking. Needs the Conduit notifier plugin on your Hermes host.")
        }
    }
}

/// Device-only and off by default: a few lines on a finished run of
/// steps, asked of Hermes as a side question (ChatStepSummaries). A run's
/// menu asks for one whatever the switch says.
private struct StepSummarySettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @AppStorage(ChatStepSummaries.preferenceKey) private var enabled = ChatStepSummaries.defaultEnabled
    @AppStorage(ChatStepSummaries.maxStepsKey) private var maxSteps = ChatStepSummaries.defaultMaxSteps

    var body: some View {
        ConduitSettingsSection(
            title: AppLocalization.string("Step summaries", table: .settings),
            symbol: "text.line.first.and.arrowtriangle.forward",
            tint: .conduitAura
        ) {
            Text("When a reply took several steps, Hermes looks back on them in a short paragraph: what it set out to do and why each step came next, shown under the folded steps.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Text("Each summary is one more short request to your model. It reuses the chat's prompt cache and never changes the chat.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Text("On or off, you can touch and hold any folded steps and choose Explain these steps, or a single finished step and choose Explain this step.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Toggle("Describe finished steps", isOn: $enabled)
                .tint(.conduitAccent)
                .accessibilityHint("Summaries are kept on this device.")
            Stepper(value: $maxSteps, in: ChatStepSummaries.maxStepsRange, step: 5) {
                // The limit the check uses, should a stored value be out of range.
                Text(AppLocalization.string("Skip runs over \(String(ChatStepSummaries.clampedMaxSteps(maxSteps))) steps", table: .settings))
            }
            .disabled(!enabled)
        }
    }
}

/// Show reply speed (Reply speed in the feature map): each reply's tokens
/// per second at the start of its row, as the plugin measured it; Show
/// provider names who served it when an aggregator picked one. Each kept
/// on this device, off by default.
private struct ReplySpeedSettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @AppStorage(ReplySpeeds.preferenceKey) private var enabled = false
    @AppStorage(ReplySpeeds.providerPreferenceKey) private var providerShown = false

    var body: some View {
        ConduitSettingsSection(
            title: AppLocalization.string("Reply speed", table: .settings),
            symbol: "gauge.with.dots.needle.67percent",
            tint: .conduitAura
        ) {
            Text(AppLocalization.string("Shows how fast each reply was written, in tokens per second, at the start of its row. The Conduit plugin measures it from your provider's token counts and the time the model spent writing, so replies from before plugin 0.204.0 show none.", table: .settings))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Toggle(AppLocalization.string("Show reply speed", table: .settings), isOn: $enabled)
                .tint(.conduitAccent)
            Text(AppLocalization.string("When OpenRouter or another service that routes requests picks the provider, names the one that answered each reply, after its speed. Needs a Conduit plugin update; replies from before it show none.", table: .settings))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Toggle(AppLocalization.string("Show provider", table: .settings), isOn: $providerShown)
                .tint(.conduitAccent)
        }
    }
}

/// Scheduled job reports (Cron jobs delivered to a bot in the feature map):
/// a report a job only shows in a Bot Chat opens in full instead of folded
/// to its first lines. Kept on this device, off by default.
private struct CronReportSettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @AppStorage(CronReportCard.opensInFullKey) private var opensInFull = false

    var body: some View {
        ConduitSettingsSection(
            title: AppLocalization.string("Scheduled job reports", table: .settings),
            symbol: "clock.arrow.circlepath",
            tint: .conduitAura
        ) {
            Text(AppLocalization.string("A report a scheduled job shows in a Bot Chat is folded to its first lines until you open it. Turn this on to show every report in full; Show less still folds one.", table: .settings))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Toggle(AppLocalization.string("Open reports in full", table: .settings), isOn: $opensInFull)
                .tint(.conduitAccent)
        }
    }
}

/// Shown at the top of Settings when the host's Conduit plugin is older
/// than this build wants, or needs a restart to finish updating. Opens
/// Settings > Conduit plugin, where the update runs.
private struct NotifierPluginUpdateNotice: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let status: NotifierPluginStatus
    /// Names the dashboard when several are saved: each has its own host.
    let dashboardLabel: String?
    /// The gateway already restarted: only the dashboard is left.
    var onlyDashboardLeft = false
    let open: () -> Void

    var body: some View {
        ConduitSettingsSection(
            // Missing, on the host but not running, or managed by the host:
            // there's nothing to update.
            title: status.offersInstall || status.isNotServed || status.isManaged
                ? AppLocalization.string("Conduit plugin")
                : AppLocalization.string("Update the Conduit plugin"),
            symbol: "arrow.down.circle",
            tint: .orange
        ) {
            Text(detail)
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Button(action: open) {
                Label(AppLocalization.string("Open Conduit plugin", table: .settings), systemImage: "puzzlepiece.extension")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .frame(minHeight: 44)
            }
            .conduitGlassControl(cornerRadius: 16, tint: .orange.opacity(0.14))
        }
        .accessibilityIdentifier("settings.notifier-update")
    }

    private var detail: String {
        if status.isNotServed {
            return AppLocalization.string("Installed on this dashboard's host, but the dashboard doesn't run it. Turn it on in Hermes, then restart the gateway and the dashboard.")
        }
        if status.offersInstall {
            return AppLocalization.string("Missing or out of date on this dashboard's host, so features like taking chats over from Hermes Desktop won't work.")
        }
        if onlyDashboardLeft && !status.updateRecommended {
            if let label = dashboardLabel {
                return AppLocalization.string("The Conduit plugin on \(label) was updated, and only its dashboard needs a restart to use it.", table: .settings)
            }
            return AppLocalization.string("The Conduit plugin on your Hermes host was updated, and only the Hermes dashboard needs a restart to use it.", table: .settings)
        }
        switch (dashboardLabel, status.restartPending && !status.updateRecommended) {
        case (let label?, true):
            return AppLocalization.string("The Conduit plugin on \(label) was updated, and Hermes needs a restart to use it.", table: .settings)
        case (.none, true):
            return AppLocalization.string("The Conduit plugin on your Hermes host was updated, and Hermes needs a restart to use it.", table: .settings)
        case (let label?, false):
            return AppLocalization.string("A newer Conduit plugin is available for \(label). Conduit can update it for you.", table: .settings)
        case (.none, false):
            return AppLocalization.string("A newer Conduit plugin is available for your Hermes host. Conduit can update it for you.", table: .settings)
        }
    }
}

private struct DeviceHapticsSettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @AppStorage(Haptics.preferenceKey) private var enabled = true
    @AppStorage(Haptics.toolStepsPreferenceKey) private var toolSteps = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ConduitSettingsSection(
            title: AppLocalization.string("Haptic feedback"),
            symbol: "waveform",
            tint: .conduitAura
        ) {
            Text("Conduit-generated vibration feedback for actions and response progress. iOS system controls can still provide their own feedback.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Toggle("Haptic feedback", isOn: $enabled.animation(ConduitMotion.ease(reduceMotion: reduceMotion)))
                .labelsHidden()
                .tint(.conduitAccent)
                .onChange(of: enabled) { _, enabled in
                    Haptics.enabled = enabled
                }
            if enabled {
                Toggle("Tool step haptics", isOn: $toolSteps)
                    .tint(.conduitAccent)
                Text("A soft tap for each tool step while a reply is written. The start and end of a reply are felt either way.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct ChatReturnBehaviorSettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let persistBehavior: (ChatResumeBehavior) -> Void
    let persistSurface: (ChatReturnSurface) -> Void
    @State private var behavior: ChatResumeBehavior
    @State private var surface: ChatReturnSurface
    /// V2 opens on Chats, or on the chat iOS closed it on (#1559), so it
    /// has no "Open to" choice.
    @AppStorage(V2ShellPreference.key) private var usesV2 = V2ShellPreference.defaultValue

    init(
        initialBehavior: ChatResumeBehavior,
        persistBehavior: @escaping (ChatResumeBehavior) -> Void,
        initialSurface: ChatReturnSurface,
        persistSurface: @escaping (ChatReturnSurface) -> Void
    ) {
        self.persistBehavior = persistBehavior
        self.persistSurface = persistSurface
        _behavior = State(initialValue: initialBehavior)
        _surface = State(initialValue: initialSurface)
    }

    var body: some View {
        ConduitSettingsSection(
            title: AppLocalization.string("When returning to Conduit", table: .settings),
            symbol: "arrow.uturn.backward.circle",
            tint: .conduitAccent
        ) {
            Group {
                if usesV2 {
                    Text("Stored only on this device, not in your Hermes profile. If iOS closes Conduit while you're away, it reopens a chat when you come back. If you swipe Conduit away, it opens on Chats. Choose whether that chat is the one you left, at your exact reading position, the newest conversation, or a new chat.")
                } else {
                    Text("Stored only on this device, not in your Hermes profile. Choose which surface Conduit opens to and whether it preserves your exact reading position, follows the newest conversation, or starts a new chat.")
                }
            }
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
            if !usesV2 {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Open to")
                        .scaledFont(.subheadline.weight(.semibold))
                    Picker("Open to", selection: Binding(get: { surface }, set: chooseSurface)) {
                        ForEach(ChatReturnSurface.allCases, id: \.self) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityHint(
                        surface == .sessions
                            ? AppLocalization.string("Conduit opens to the session list. Used if you dismiss it without choosing another conversation.", table: .settings)
                            : AppLocalization.string("Conduit opens to your conversation.", table: .settings)
                    )
                    if surface == .sessions {
                        Text("Used if you dismiss the session list without choosing another conversation.")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Conversation")
                    .scaledFont(.subheadline.weight(.semibold))
                Picker("Conversation", selection: Binding(get: { behavior }, set: chooseBehavior)) {
                    Text("Continue").tag(ChatResumeBehavior.continueWhereLeftOff)
                    Text("Latest").tag(ChatResumeBehavior.latestActivity)
                    Text("New chat").tag(ChatResumeBehavior.newChat)
                }
                .pickerStyle(.segmented)
                .accessibilityHint("Choose whether Conduit preserves your exact reading position, follows the newest conversation, or starts a new chat.")
            }
        }
    }

    private func chooseBehavior(_ next: ChatResumeBehavior) {
        guard next != behavior else { return }
        behavior = next
        persistBehavior(next)
    }

    private func chooseSurface(_ next: ChatReturnSurface) {
        guard next != surface else { return }
        surface = next
        persistSurface(next)
    }
}
private struct ResponseBehaviorSettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let initialMode: BusyInputMode
    let save: (BusyInputMode) async -> Bool
    @State private var mode: BusyInputMode
    @State private var saving = false
    @State private var error: String?

    init(initialMode: BusyInputMode, save: @escaping (BusyInputMode) async -> Bool) {
        self.initialMode = initialMode
        self.save = save
        _mode = State(initialValue: initialMode)
    }

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("During a response", table: .settings), symbol: BusyInputMode.steer.symbol, tint: .conduitAccent) {
            Text("Steer adds guidance to the active turn. Queue sends the message once it finishes. Interrupt stops it before handling the new message.")
                .scaledFont(.footnote).foregroundStyle(.secondary)
            Picker("Messages during a response", selection: Binding(get: { mode }, set: choose)) {
                Text("Steer").tag(BusyInputMode.steer)
                Text("Queue").tag(BusyInputMode.queue)
                Text("Interrupt").tag(BusyInputMode.interrupt)
            }
            .pickerStyle(.segmented)
            .disabled(saving)
            if let error { Text(error).scaledFont(.caption).foregroundStyle(.red) }
        }
    }

    private func choose(_ next: BusyInputMode) {
        guard next != mode else { return }
        let previous = mode
        mode = next
        Task {
            saving = true
            guard await save(next) else {
                mode = previous
                error = AppLocalization.string("Could not save this setting. Restored the previous choice.", table: .settings)
                saving = false
                return
            }
            saving = false
        }
    }
}

/// A titled run of a menu picker's choices, shown as a submenu that opens
/// in place, so a long list (every provider's models) reads as its groups.
/// An untitled group's choices sit in the menu itself.
struct ConduitMenuGroup<ID: Hashable> {
    var title: String?
    var choices: [(id: ID, title: String)]
}

/// A custom menu picker matching the Chat settings selector style,
/// used by Model and Delegate model settings for visual consistency.
/// The settings picker row: the setting's name on the left and its current
/// value on the right ("Provider    OpenRouter"), the whole row opening the
/// menu. Every menu-style choice in Settings uses it, so a bare value never
/// floats on its own. Choice titles arrive localized.
struct ConduitMenuPicker<ID: Hashable, Label: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let label: Label
    let value: ID
    let groups: [ConduitMenuGroup<ID>]
    let onSelect: (ID) -> Void

    init(value: ID, choices: [(id: ID, title: String)], onSelect: @escaping (ID) -> Void, @ViewBuilder label: () -> Label) {
        self.init(value: value, groups: [ConduitMenuGroup(title: nil, choices: choices)], onSelect: onSelect, label: label)
    }

    init(value: ID, groups: [ConduitMenuGroup<ID>], onSelect: @escaping (ID) -> Void, @ViewBuilder label: () -> Label) {
        self.value = value
        self.groups = groups
        self.onSelect = onSelect
        self.label = label()
    }

    /// The pick's name in the row: a grouped choice names its group too
    /// ("gpt-5 · openrouter"), as the row stands without the menu.
    private var displayedTitle: String {
        for group in groups {
            if let choice = group.choices.first(where: { $0.id == value }) {
                guard let groupTitle = group.title else { return choice.title }
                return "\(choice.title) · \(groupTitle)"
            }
        }
        return (value as? String) ?? String(describing: value)
    }

    private func choiceButton(_ choice: (id: ID, title: String)) -> some View {
        Button {
            onSelect(choice.id)
        } label: {
            if choice.id == value {
                SwiftUI.Label(choice.title, systemImage: "checkmark")
            } else {
                Text(verbatim: choice.title)
            }
        }
        .accessibilityAddTraits(choice.id == value ? .isSelected : [])
    }

    private var valueText: Text {
        Text(displayedTitle.isEmpty ? AppLocalization.string("Default") : displayedTitle)
    }

    private var chevron: some View {
        Image(systemName: "chevron.up.chevron.down").foregroundStyle(.secondary).accessibilityHidden(true)
    }

    var body: some View {
        Menu {
            ForEach(groups.indices, id: \.self) { groupIndex in
                let group = groups[groupIndex]
                if let title = group.title {
                    Menu {
                        ForEach(group.choices.indices, id: \.self) { index in
                            choiceButton(group.choices[index])
                        }
                    } label: {
                        // The group holding the pick says so while closed.
                        if group.choices.contains(where: { $0.id == value }) {
                            SwiftUI.Label(title, systemImage: "checkmark")
                        } else {
                            Text(verbatim: title)
                        }
                    }
                } else {
                    ForEach(group.choices.indices, id: \.self) { index in
                        choiceButton(group.choices[index])
                    }
                }
            }
        } label: {
            Group {
                // Large text: the value goes under the name, as in
                // SettingsMetricRow, instead of squeezing beside it.
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 2) {
                        label
                        HStack {
                            valueText.accessibilityHidden(true)
                            Spacer(minLength: 8)
                            chevron
                        }
                    }
                } else {
                    // The value never wraps beside the name: when both
                    // don't fit on one line ("Right away, with a
                    // notification"), it goes under the name, on one line.
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            // One line here, so a long name can't fit this
                            // candidate by wrapping beside the value.
                            label.lineLimit(1)
                            Spacer(minLength: 8)
                            valueText.fixedSize().accessibilityHidden(true)
                            chevron
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            label
                            HStack {
                                valueText.lineLimit(1).accessibilityHidden(true)
                                Spacer(minLength: 8)
                                chevron
                            }
                        }
                    }
                }
            }
            .scaledFont(.subheadline.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 6).frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        // VoiceOver reads "Name, Value" like a picker instead of one run-on label.
        .accessibilityValue(valueText)
        .conduitGlassControl(cornerRadius: 14)
    }
}

/// A models list's state when it isn't drawn as models: the Model page
/// editors' stand-in for their pickers until the catalog has rows, and the
/// failed row with Try Again under the voice and Pulse pickers' models.
struct ModelCatalogPlaceholder: View {
    let state: ModelCatalogState
    let retry: () -> Void

    var body: some View {
        switch state {
        case .loading:
            ProgressView("Loading available models…")
        case .ready:
            // Callers show their pickers instead; never a spinner that
            // can't end.
            EmptyView()
        case .failed:
            Text(AppLocalization.string("Could not load models.", table: .settings))
                .scaledFont(.footnote).foregroundStyle(.secondary)
            Button(AppLocalization.string("Try Again"), action: retry)
                .buttonStyle(.settings)
        case .empty:
            Text("No models are available from this gateway.")
                .scaledFont(.footnote).foregroundStyle(.secondary)
        }
    }
}

/// When a page that opens on a kept answer (#1533) can save: a single
/// setting saves at once, but a save that writes several values or a
/// whole list waits for Hermes' answer, since the kept one may be stale,
/// and for a save already on its way. `ready`: what it writes is complete.
enum KeptAnswerGate {
    static func canSave(answered: Bool, saving: Bool, ready: Bool = true) -> Bool {
        answered && !saving && ready
    }
}

private struct ProfileModelSettingsDetail: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// The catalog and defaults Hermes gave last time, kept on the phone:
    /// the page opens on them while it asks again (#1533).
    let kept: () -> ProfileModelDefaults?
    let load: () async -> ProfileModelDefaults?
    let save: (String, String, String) async -> Bool
    /// Raised when a provider or the default changed elsewhere on the page:
    /// Hermes is asked again, and picks changed here stay.
    var refresh = 0
    @State private var defaults: ProfileModelDefaults?
    @State private var provider = ""
    @State private var model = ""
    @State private var reasoning = "medium"
    @State private var saving = false
    @State private var error: String?
    @State private var loadFailed = false
    /// Hermes has answered. Until then the page shows what it kept, and
    /// Save waits: it writes all three, and a kept one may be stale.
    @State private var answered = false
    /// Counts the catalog reads, so a read again a later read overtook
    /// never lands.
    @State private var catalogRead = 0
    /// Counts the whole-page reads, so an older one never lands over a
    /// newer one.
    @State private var pageRead = 0
    /// The newest catalog read whose models are shown.
    @State private var catalogLanded = 0
    /// Counts the saves Hermes took, so a read asked before one never puts
    /// back what the save replaced.
    @State private var savesLanded = 0
    /// A pick was changed here: Hermes' answer then updates the catalog
    /// under the picks, not the picks.
    @State private var edited = false

    /// What the Model page lists: the catalog kept or Hermes', picked from
    /// once Hermes answers. A saved model the catalog no longer lists shows
    /// on top as the pick, never as a different one.
    private var chooserCatalog: ModelChooserCatalog {
        ModelChooserCatalog(providers: defaults?.providers ?? [], loaded: defaults != nil, answered: answered, failed: loadFailed)
    }

    private func chooseReasoning(_ next: String) {
        guard next != reasoning else { return }
        reasoning = next
        edited = true
    }

    /// The top of the Model page; the page around it scrolls and titles it.
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            ConduitSettingsSection(title: AppLocalization.string("Default model", table: .settings), symbol: "cpu", tint: .conduitAccent) {
                Text("These defaults apply to new sessions in this profile.")
                    .scaledFont(.footnote).foregroundStyle(.secondary)
                let catalog = ModelCatalogState.of(providers: defaults?.providers, failed: loadFailed)
                if catalog == .ready || (defaults != nil && loadFailed) {
                    NavigationLink {
                        ModelChooserPage(
                            title: AppLocalization.string("Default model", table: .settings),
                            catalog: chooserCatalog,
                            retry: { Task { await reload() } },
                            pick: provider.isEmpty && model.isEmpty ? nil : ModelChooserPick(provider: provider, model: model),
                            reasoning: ModelChooserReasoning(effort: reasoning, set: chooseReasoning),
                            onDefault: {},
                            onPick: { option, item in
                                guard option.name != provider || item.id != model else { return }
                                provider = option.name
                                model = item.id
                                edited = true
                            }
                        )
                    } label: {
                        let lines = ModelChooserLinkRow.lines(
                            pick: provider.isEmpty && model.isEmpty ? nil : ModelChooserPick(provider: provider, model: model),
                            providers: defaults?.providers ?? [],
                            defaultTitle: AppLocalization.string("Not set"),
                            reasoning: ReasoningEffortLevel.displayTitle(for: reasoning),
                            hiding: appState.modelVisibility
                        )
                        ModelChooserLinkRow(title: AppLocalization.string("Model"), value: lines.value, detail: lines.detail)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.defaultModel")
                    if loadFailed && !answered {
                        // The kept catalog stays up; Save waits for Hermes.
                        ModelCatalogPlaceholder(state: .failed) { Task { await reload() } }
                    }
                } else {
                    ModelCatalogPlaceholder(state: catalog) { Task { await reload() } }
                }
            }
            Button { persist() } label: { Label(saving ? AppLocalization.string("Saving…") : AppLocalization.string("Save model defaults", table: .settings), systemImage: "checkmark").frame(maxWidth: .infinity).padding(.vertical, 6).frame(minHeight: 46) }
                .disabled(!KeptAnswerGate.canSave(answered: answered, saving: saving, ready: !provider.isEmpty && !model.isEmpty))
                .conduitGlassControl(cornerRadius: 17, tint: .conduitAccent.opacity(0.18))
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").scaledFont(.footnote).foregroundStyle(.red) }
        }
        // What it showed last time, before the first frame; Hermes'
        // answer follows.
        .onAppear {
            guard defaults == nil, let keptDefaults = kept() else { return }
            show(keptDefaults)
        }
        .task {
            await reload()
            // Hermes fetches a stale provider list in the background
            // meanwhile (issue 1807).
            await ModelCatalogSettle.readAgain { await settleCatalog() }
        }
        .onChange(of: refresh) { _, _ in Task { await reload() } }
    }

    private func reload() async {
        catalogRead += 1
        pageRead += 1
        let read = (catalog: catalogRead, page: pageRead, saves: savesLanded)
        loadFailed = false
        let loaded = await load()
        // A whole-page read asked since has the newer answer.
        guard read.page == pageRead else { return }
        guard let loaded else {
            loadFailed = true
            return
        }
        // A read again that landed since keeps its newer models; a save
        // that landed meanwhile keeps its picks.
        let newerModels = catalogLanded > read.catalog ? defaults?.providers : nil
        show(loaded, picks: read.saves == savesLanded)
        if let newerModels { defaults?.providers = newerModels } else { catalogLanded = read.catalog }
        answered = true
    }

    /// The read again (issue 1807) takes only Hermes' models, so a save
    /// that lands while it's asked keeps its picks; one that fails leaves
    /// the page as it is.
    private func settleCatalog() async {
        // After a first read that failed, the whole page reads again.
        guard answered else { return await reload() }
        catalogRead += 1
        let asked = catalogRead
        guard let loaded = await load(), asked == catalogRead, defaults != nil else { return }
        defaults?.providers = loaded.providers
        catalogLanded = asked
    }

    /// The catalog, and the picks unless they were changed here.
    private func show(_ loaded: ProfileModelDefaults, picks: Bool = true) {
        defaults = loaded
        guard picks, !edited else { return }
        (provider, model) = loaded.selection
        reasoning = loaded.reasoning
    }

    private func persist() {
        Task {
            guard defaults != nil else { return }
            saving = true
            error = nil
            if await save(provider, model, reasoning) {
                // Hermes holds the picks now; its next answer shows them.
                edited = false
                savesLanded += 1
            } else {
                error = AppLocalization.string("Could not save model defaults.", table: .settings)
            }
            saving = false
        }
    }
}

private struct DelegationModelSettings: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// The catalog and settings Hermes gave last time, kept on the phone:
    /// the card opens on them while it asks again (#1533).
    let keptModels: () -> ProfileModelDefaults?
    let keptSettings: ([String]) -> [String: ProfileSettingValue]?
    let loadModels: () async -> ProfileModelDefaults?
    let loadSettings: ([String]) async -> [String: ProfileSettingValue]
    let save: (String, ProfileSettingValue) async -> Bool
    @State private var defaults: ProfileModelDefaults?
    @State private var provider = ""
    @State private var model = ""
    @State private var reasoning = "medium"
    @State private var saving = false
    @State private var error: String?
    @State private var loadFailed = false
    /// Hermes' catalog is in. Until then Save waits: it writes all three,
    /// and a kept one may be stale.
    @State private var answered = false
    /// Counts the catalog reads, so a read again a later read overtook
    /// never lands.
    @State private var catalogRead = 0
    /// Counts the whole-page reads, so an older one never lands over a
    /// newer one.
    @State private var pageRead = 0
    /// The newest catalog read whose models are shown.
    @State private var catalogLanded = 0
    /// Counts the saves Hermes took, so a read asked before one never puts
    /// back what the save replaced.
    @State private var savesLanded = 0
    /// A pick was changed here: Hermes' answer leaves the picks alone.
    @State private var edited = false

    private static let settingKeys = ["delegation.provider", "delegation.model", "delegation.reasoning_effort"]
    /// The delegate's own pick; nil inherits the chat model. A model saved
    /// without a provider runs on the chat's provider.
    private var chooserPick: ModelChooserPick? {
        guard !provider.isEmpty || !model.isEmpty else { return nil }
        let chatProvider = provider.isEmpty ? defaults?.providers.first(where: \.isCurrent)?.name ?? "" : provider
        return ModelChooserPick(provider: chatProvider, model: model)
    }

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Delegate model", table: .settings), symbol: "point.3.connected.trianglepath.dotted", tint: .conduitAccent) {
            Text("Delegate agents run on the chat model unless you pick one of their own.")
                .scaledFont(.footnote).foregroundStyle(.secondary)
            let catalog = ModelCatalogState.of(providers: defaults?.providers, failed: loadFailed)
            if catalog == .ready || (defaults != nil && loadFailed) {
                NavigationLink {
                    ModelChooserPage(
                        title: AppLocalization.string("Delegate model", table: .settings),
                        catalog: ModelChooserCatalog(providers: defaults?.providers ?? [], loaded: defaults != nil, answered: answered, failed: loadFailed),
                        retry: { Task { await reload() } },
                        defaultChoice: ModelChooserDefault(title: AppLocalization.string("Inherit chat model", table: .settings)),
                        pick: chooserPick,
                        isPicked: { option, item in
                            // An inherited provider is the chat row's.
                            (provider.isEmpty ? option.isCurrent : option.name == provider) && item.id == model
                        },
                        reasoning: ModelChooserReasoning(
                            effort: reasoning,
                            inheritTitle: AppLocalization.string("Inherit chat reasoning", table: .settings),
                            levels: ReasoningEffortLevel.allCases.filter { $0 != .off },
                            set: { next in
                                guard next != reasoning else { return }
                                reasoning = next
                                edited = true
                            }
                        ),
                        onDefault: {
                            guard !provider.isEmpty || !model.isEmpty else { return }
                            provider = ""
                            model = ""
                            edited = true
                        },
                        onPick: { option, item in
                            // The row already picked keeps how it's saved.
                            guard !((provider.isEmpty ? option.isCurrent : option.name == provider) && item.id == model) else { return }
                            // A model on the chat's provider leaves the
                            // provider inherited, so it follows the chats'.
                            if !(provider.isEmpty && option.isCurrent) { provider = option.name }
                            model = item.id
                            edited = true
                        }
                    )
                } label: {
                    let lines = ModelChooserLinkRow.lines(
                        pick: chooserPick,
                        providers: defaults?.providers ?? [],
                        defaultTitle: AppLocalization.string("Inherit chat model", table: .settings),
                        reasoning: reasoning.isEmpty ? nil : ReasoningEffortLevel.displayTitle(for: reasoning),
                        hiding: appState.modelVisibility
                    )
                    ModelChooserLinkRow(title: AppLocalization.string("Delegate model", table: .settings), value: lines.value, detail: lines.detail)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.delegateModel")
                if loadFailed && !answered {
                    // The kept catalog stays up; Save waits for Hermes.
                    ModelCatalogPlaceholder(state: .failed) { Task { await reload() } }
                }
            } else {
                ModelCatalogPlaceholder(state: catalog) { Task { await reload() } }
            }
            Button { persist() } label: { Label(saving ? AppLocalization.string("Saving…") : AppLocalization.string("Save delegate defaults", table: .settings), systemImage: "checkmark").frame(maxWidth: .infinity).padding(.vertical, 6).frame(minHeight: 44) }
                .disabled(!KeptAnswerGate.canSave(answered: answered, saving: saving, ready: defaults != nil))
                .conduitGlassControl(cornerRadius: 15, tint: .conduitAccent.opacity(0.18))
            if let error { Text(error).scaledFont(.caption).foregroundStyle(.red) }
        }
        // What it showed last time, before the first frame; Hermes'
        // answer follows.
        .onAppear {
            guard defaults == nil, let models = keptModels(), let settings = keptSettings(Self.settingKeys) else { return }
            show(models, settings: settings)
        }
        .task {
            await reload()
            // Hermes fetches a stale provider list in the background
            // meanwhile (issue 1807).
            await ModelCatalogSettle.readAgain { await settleCatalog() }
        }
    }

    private func reload() async {
        catalogRead += 1
        pageRead += 1
        let read = (catalog: catalogRead, page: pageRead, saves: savesLanded)
        loadFailed = false
        async let modelRequest = loadModels()
        async let settingRequest = loadSettings(Self.settingKeys)
        let (loaded, settings) = await (modelRequest, settingRequest)
        // A whole-page read asked since has the newer answer.
        guard read.page == pageRead else { return }
        // A catalog that didn't load says so, with Try Again, instead of
        // loading forever; a re-load that fails keeps the one it had.
        if loaded == nil { loadFailed = true }
        // A read again that landed since keeps its newer models; a save
        // that landed meanwhile keeps its picks.
        let newerModels = catalogLanded > read.catalog ? defaults?.providers : nil
        show(loaded, settings: settings, picks: read.saves == savesLanded)
        if let newerModels { defaults?.providers = newerModels } else if loaded != nil { catalogLanded = read.catalog }
        if loaded != nil { answered = true }
    }

    /// The read again (issue 1807) takes only Hermes' models, so a save
    /// that lands while it's asked keeps its picks; one that fails leaves
    /// the page as it is.
    private func settleCatalog() async {
        // After a first read that failed, the whole page reads again.
        guard answered else { return await reload() }
        catalogRead += 1
        let asked = catalogRead
        guard let loaded = await loadModels(), asked == catalogRead, defaults != nil else { return }
        defaults?.providers = loaded.providers
        catalogLanded = asked
    }

    /// The catalog when there is one, and the picks unless they were
    /// changed here.
    private func show(_ loaded: ProfileModelDefaults?, settings: [String: ProfileSettingValue], picks: Bool = true) {
        if let loaded { defaults = loaded }
        guard picks, !edited else { return }
        let configuredProvider = settings["delegation.provider"]?.textValue ?? ""
        let configuredModel = settings["delegation.model"]?.textValue ?? ""
        (provider, model) = defaults?.delegateSelection(provider: configuredProvider, model: configuredModel)
            ?? (configuredProvider, configuredModel)
        reasoning = settings["delegation.reasoning_effort"]?.textValue ?? ""
    }

    private func persist() {
        Task {
            saving = true
            error = nil
            let providerSaved = await save("delegation.provider", .text(provider))
            let modelSaved = providerSaved ? await save("delegation.model", .text(model)) : false
            let reasoningSaved = modelSaved ? await save("delegation.reasoning_effort", .text(reasoning)) : false
            if reasoningSaved {
                edited = false
                savesLanded += 1
            } else {
                error = AppLocalization.string("Could not save delegate defaults.", table: .settings)
            }
            saving = false
        }
    }
}

/// Holds new delegate agents on the whole Hermes (`delegation.pause`,
/// #820). Agents already working carry on.
private struct DelegationPauseSettings: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// What Hermes said last time, kept on the phone: the card opens on it
    /// while it asks again (#1533).
    let kept: () -> Bool?
    let load: () async -> Bool?
    let save: (Bool) async -> Bool?
    @State private var paused: Bool?
    @State private var loaded = false
    @State private var saving = false
    @State private var error: String?
    /// Changed here since Hermes was asked: its answer, read before the
    /// change, leaves the toggle as it is.
    @State private var changed = false

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Pause delegation", table: .settings), symbol: "pause.circle", tint: .orange) {
            if let paused {
                Toggle(isOn: Binding(get: { paused }, set: { change(to: $0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pause new delegate agents").scaledFont(.subheadline.weight(.medium))
                        Text("Hermes starts no new delegate agents while this is on. Agents already working carry on. This applies to every profile on this Hermes.")
                            .scaledFont(.caption).foregroundStyle(.secondary)
                    }
                }
                .tint(.conduitAccent)
                .disabled(saving)
                .padding(.vertical, 2)
                .accessibilityIdentifier("settings.delegationPause")
            } else if loaded {
                Text("This Hermes can't pause delegation, or Conduit isn't connected.")
                    .scaledFont(.footnote).foregroundStyle(.secondary)
                Button { Task { await reload() } } label: {
                    Label("Try again", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.settings)
            } else {
                ProgressView().controlSize(.small)
            }
            if let error { Text(error).scaledFont(.caption).foregroundStyle(.red) }
        }
        .onAppear {
            guard paused == nil, !loaded, let keptState = kept() else { return }
            paused = keptState
        }
        .task { await reload() }
    }

    private func reload() async {
        changed = false
        // Try again shows it's asking; a toggle on screen stays up.
        if paused == nil { loaded = false }
        let state = await load()
        // A change made meanwhile keeps its choice, and a read that fails
        // keeps a state already shown (kept, or read before).
        if !changed, let state { paused = state }
        loaded = true
    }

    private func change(to next: Bool) {
        guard !saving else { return }
        saving = true
        changed = true
        Task {
            error = nil
            if let state = await save(next) {
                paused = state
            } else {
                error = AppLocalization.string("Could not change the delegation pause.", table: .settings)
            }
            saving = false
        }
    }
}

/// The Model page's `fallback_providers`: the models Hermes tries, in
/// order, when the default model fails. Memory & delegation's subagent
/// fallbacks (`delegation.fallback_providers`) too, which follow the
/// chat's until they have their own (`offersInherit`).
private struct FallbackModelsSettings: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var appLanguage = AppLanguageStore.shared
    var title = AppLocalization.string("Fallback models", table: .settings)
    var caption = AppLocalization.string("If the default model fails, Hermes tries these in order.", table: .settings)
    /// The list can follow another one (null) instead of having its own.
    var offersInherit = false
    /// The catalog and list Hermes gave last time, kept on the phone: the
    /// editor opens on them while it asks again (#1533).
    let keptModels: () -> ProfileModelDefaults?
    let kept: () -> ProfileFallbackChain?
    let loadModels: () async -> ProfileModelDefaults?
    let load: () async -> ProfileFallbackChain?
    let save: (ProfileFallbackChain) async -> Bool
    /// Raised when a provider was added or removed: the catalog is read
    /// again, the rows being edited stay.
    var refresh = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var defaults: ProfileModelDefaults?
    @State private var entries: [ProfileFallbackModel] = []
    @State private var saved: [ProfileFallbackModel] = []
    /// Follows the other list (only with `offersInherit`).
    @State private var inherits = false
    @State private var savedInherits = false
    @State private var loaded = false
    /// Hermes' list is in. Until then the kept list can't be edited or
    /// saved: a save replaces the whole list, and the kept one may be
    /// stale and has no credentials (an entry's `api_key`) to write back.
    @State private var answered = false
    /// Counts the catalog reads, so a read again a later read overtook
    /// never lands.
    @State private var catalogRead = 0
    /// Counts the whole-page reads, so an older one never lands over a
    /// newer one.
    @State private var pageRead = 0
    /// The newest catalog read whose models are shown.
    @State private var catalogLanded = 0
    /// Counts the saves Hermes took, so a read asked before one never puts
    /// back what the save replaced.
    @State private var savesLanded = 0
    @State private var saving = false
    @State private var error: String?
    /// Add fallback's Model page is open.
    @State private var addingFallback = false
    /// The last read of the models failed (not a save).
    @State private var catalogFailed = false

    private var providers: [ProviderInfo] { defaults?.providers ?? [] }

    /// Changed since Hermes' list, and every listed fallback complete
    /// unless the list follows the other one.
    private var canSave: Bool {
        let shownInherits = offersInherit && inherits
        guard shownInherits != savedInherits || (!shownInherits && entries != saved) else { return false }
        return shownInherits || entries.allSatisfy(\.isComplete)
    }

    var body: some View {
        ConduitSettingsSection(title: title, symbol: "arrow.triangle.branch", tint: .conduitAura) {
            Text(caption)
                .scaledFont(.footnote).foregroundStyle(.secondary)
            if !loaded {
                // A list that didn't load is never edited: saving it would
                // replace the real one.
                if error == nil {
                    ProgressView("Loading available models…")
                } else {
                    Button(AppLocalization.string("Try Again")) { Task { await reload() } }
                        .buttonStyle(.settings)
                }
            } else {
                if offersInherit {
                    Picker(AppLocalization.string("Fallbacks", table: .settings), selection: Binding(
                        get: { inherits },
                        set: { next in withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { inherits = next } }
                    )) {
                        Text("Same as the chat").tag(true)
                        Text("Their own").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(!answered || saving)
                    .accessibilityIdentifier("settings.delegateFallbacks.inherit")
                }
                if !(offersInherit && inherits) {
                    if entries.isEmpty {
                        Text(offersInherit ? AppLocalization.string("None: a subagent's model that fails isn't retried on another.", table: .settings) : AppLocalization.string("No fallback models yet.", table: .settings))
                            .scaledFont(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        entryRow(index: index, entry: entry)
                            .disabled(!answered)
                    }
                }
                AdaptiveStack(spacing: 8) {
                    if !(offersInherit && inherits) {
                        Button { addingFallback = true } label: { Label(AppLocalization.string("Add fallback", table: .settings), systemImage: "plus") }
                            .buttonStyle(.settings)
                            .disabled(!KeptAnswerGate.canSave(answered: answered, saving: saving, ready: !providers.isEmpty))
                    }
                    Button(saving ? AppLocalization.string("Saving…") : AppLocalization.string("Save fallbacks", table: .settings)) { persist() }
                        .buttonStyle(.settingsPrimary)
                        .disabled(!KeptAnswerGate.canSave(answered: answered, saving: saving, ready: canSave))
                }
                if !(offersInherit && inherits), entries.contains(where: { !$0.isComplete }) {
                    Text("Pick a provider and model for every fallback to save.")
                        .scaledFont(.caption).foregroundStyle(.secondary)
                }
                if !answered && error != nil {
                    // The kept list stays up; editing waits for Hermes.
                    Button(AppLocalization.string("Try Again")) { Task { await reload() } }
                        .buttonStyle(.settings)
                }
            }
            if let error { Text(error).scaledFont(.caption).foregroundStyle(.red) }
        }
        .navigationDestination(isPresented: $addingFallback) { addChooser }
        // What it showed last time, before the first frame; Hermes'
        // answer follows.
        .onAppear {
            guard !loaded, let models = keptModels(), let keptChain = kept() else { return }
            defaults = models
            entries = keptChain.entries
            saved = keptChain.entries
            inherits = keptChain.inherits
            savedInherits = keptChain.inherits
            loaded = true
        }
        .task {
            await reload()
            // Hermes fetches a stale provider list in the background
            // meanwhile (issue 1807).
            await ModelCatalogSettle.readAgain { await settleCatalog() }
        }
        .onChange(of: refresh) { _, _ in
            Task {
                catalogRead += 1
                let asked = catalogRead
                // A read asked since has the newer models.
                if let models = await loadModels(), asked == catalogRead {
                    defaults = models
                    catalogLanded = asked
                }
            }
        }
    }

    private func entryRow(index: Int, entry: ProfileFallbackModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(AppLocalization.string("Fallback \(String(index + 1))", table: .settings))
                    .scaledFont(.subheadline.weight(.semibold))
                Spacer()
                Menu {
                    if index > 0 {
                        Button { move(entry.id, by: -1) } label: { Label(AppLocalization.string("Move up"), systemImage: "arrow.up") }
                    }
                    if index < entries.count - 1 {
                        Button { move(entry.id, by: 1) } label: { Label(AppLocalization.string("Move down"), systemImage: "arrow.down") }
                    }
                    Button(role: .destructive) { entries.removeAll { $0.id == entry.id } } label: { Label(AppLocalization.string("Delete"), systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis")
                        .scaledFont(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(AppLocalization.string("More")))
                .accessibilityValue(Text(verbatim: entry.model))
            }
            NavigationLink {
                chooser(for: entry.id)
            } label: {
                let lines = ModelChooserLinkRow.lines(
                    pick: ModelChooserPick(provider: entry.provider, model: entry.model),
                    providers: providers,
                    defaultTitle: AppLocalization.string("Not set"),
                    hiding: appState.modelVisibility
                )
                ModelChooserLinkRow(title: AppLocalization.string("Model"), value: lines.value, detail: lines.detail)
            }
            .buttonStyle(.plain)
        }
    }

    /// The Model page for a fallback, found again by id: the row may have
    /// moved or gone while the page was open. A model the catalog doesn't
    /// list stays shown as the pick, never as a different one.
    private func chooser(for id: UUID) -> some View {
        let entry = entries.first { $0.id == id }
        return ModelChooserPage(
            title: AppLocalization.string("Fallback model", table: .settings),
            catalog: chooserCatalog,
            retry: { Task { await reload() } },
            pick: entry.map { ModelChooserPick(provider: $0.provider, model: $0.model) },
            disabled: !answered || saving,
            onDefault: {},
            onPick: { option, item in choose(option, item, for: id) }
        )
    }

    /// Add fallback's page: the model picked is added at the end.
    private var addChooser: some View {
        ModelChooserPage(
            title: AppLocalization.string("Add fallback", table: .settings),
            catalog: chooserCatalog,
            retry: { Task { await reload() } },
            pick: nil,
            disabled: !answered || saving,
            onDefault: {},
            onPick: { option, item in
                entries.append(ProfileFallbackModel(provider: option.name, model: item.id))
            }
        )
    }

    private var chooserCatalog: ModelChooserCatalog {
        ModelChooserCatalog(providers: providers, loaded: defaults != nil, answered: answered, failed: catalogFailed)
    }

    private func choose(_ option: ProviderInfo, _ item: ModelInfo, for id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        if option.name != entries[index].provider {
            // Routing written for the old provider would send the new one to
            // the wrong endpoint.
            entries[index].extras = [:]
        }
        entries[index].provider = option.name
        entries[index].model = item.id
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard entries.indices.contains(target) else { return }
        entries.swapAt(index, target)
    }

    private func reload() async {
        catalogRead += 1
        pageRead += 1
        let read = (catalog: catalogRead, page: pageRead, saves: savesLanded)
        error = nil
        catalogFailed = false
        async let modelRequest = loadModels()
        async let entryRequest = load()
        let (models, loadedChain) = await (modelRequest, entryRequest)
        // A whole-page read asked since has the newer answer.
        guard read.page == pageRead else { return }
        let loadedEntries = loadedChain?.entries
        // Without the model catalog no fallback can be added or changed, so
        // a half-loaded list fails with Try Again instead of a silently
        // disabled Add. A re-load (the editor re-appearing) that fails keeps
        // the catalog and rows it already had: only the error is new.
        guard let loadedEntries, let models else {
            error = AppLocalization.string("Could not load fallback models.", table: .settings)
            catalogFailed = true
            return
        }
        // A read again that landed since has the newer models.
        if catalogLanded < read.catalog || defaults == nil {
            defaults = models
            catalogLanded = max(catalogLanded, read.catalog)
        }
        // A save that landed meanwhile holds the newer list.
        guard read.saves == savesLanded else {
            loaded = true
            answered = true
            return
        }
        // A re-load keeps fallbacks the user is still editing, but what
        // they compare against is what the host holds now: an edit changed
        // back to the old list still differs from another client's save.
        // Rows the answer didn't change stay as drawn.
        if !loaded || (entries == saved && entries != loadedEntries) {
            entries = loadedEntries
        }
        let loadedInherits = offersInherit && (loadedChain?.inherits ?? false)
        if !loaded || inherits == savedInherits { inherits = loadedInherits }
        saved = loadedEntries
        savedInherits = loadedInherits
        loaded = true
        answered = true
    }

    /// The read again (issue 1807) takes only Hermes' models, so a save
    /// that lands while it's asked keeps its picks; one that fails leaves
    /// the page as it is.
    private func settleCatalog() async {
        // After a first read that failed, the whole page reads again.
        guard answered else { return await reload() }
        catalogRead += 1
        let asked = catalogRead
        guard let models = await loadModels(), asked == catalogRead, defaults != nil else { return }
        defaults?.providers = models.providers
        catalogLanded = asked
    }

    private func persist() {
        Task {
            saving = true
            error = nil
            let next = entries
            let nextInherits = offersInherit && inherits
            if await save(ProfileFallbackChain(inherits: nextInherits, entries: next)) {
                saved = next
                savedInherits = nextInherits
                savesLanded += 1
            } else {
                error = AppLocalization.string("Could not save fallback models.", table: .settings)
            }
            saving = false
        }
    }
}

private struct MemorySettingsDetail: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let load: ([String]) async -> [String: ProfileSettingValue]
    let keptValues: ([String]) -> [String: ProfileSettingValue]?
    let save: (String, ProfileSettingValue) async -> Bool
    let loadOptions: () async -> ProfileConfigOptions
    let keptOptions: () -> ProfileConfigOptions?
    let loadModels: () async -> ProfileModelDefaults?
    let keptModels: () -> ProfileModelDefaults?
    let loadSchema: () async -> ProfileConfigSchema
    let keptSchema: () -> ProfileConfigSchema?
    let sections: [ProfileSettingSection]
    let loadDelegationPaused: () async -> Bool?
    let keptDelegationPaused: () -> Bool?
    let setDelegationPaused: (Bool) async -> Bool?
    let routing: DelegationRoutingActions
    let keptDelegateFallbacks: () -> ProfileFallbackChain?
    let loadDelegateFallbacks: () async -> ProfileFallbackChain?
    let saveDelegateFallbacks: (ProfileFallbackChain) async -> Bool
    @State private var options: ProfileConfigOptions?
    /// The routing the section shows: in a routed mode Delegate model
    /// isn't used, and says so.
    @State private var shownRouting: DelegationRouting?
    @State private var schema: ProfileConfigSchema?

    /// The subagents' fallbacks show only when this Hermes has them.
    private var hasDelegateFallbacks: Bool {
        guard let schema, !schema.isEmpty else { return false }
        return schema["delegation.fallback_providers"] != nil
    }

    var body: some View {
        let shownOptions = options ?? keptOptions() ?? ProfileConfigOptions()
        ProfileConfigSettingsPage(
            title: AppLocalization.string("Memory & delegation", table: .settings),
            subtitle: AppLocalization.string("Long-term context and delegate-agent defaults.", table: .settings),
            fields: [],
            load: load,
            keptValues: keptValues,
            save: save,
            optionOverrides: ["memory.provider": shownOptions.memoryProviders, "context.engine": shownOptions.contextEngines],
            trailingSection: AnyView(
                VStack(spacing: 24) {
                    DelegationRoutingSettings(actions: routing, onRouting: { shownRouting = $0 })
                    let routed = shownRouting?.routesOwnSubagentModel ?? false
                    DelegationModelSettings(
                        keptModels: keptModels,
                        keptSettings: keptValues,
                        loadModels: loadModels,
                        loadSettings: load,
                        save: save
                    )
                    .disabled(routed)
                    .opacity(routed ? 0.45 : 1)
                    .accessibilityHint(routed ? Text(AppLocalization.string("Not used while routes pick each subagent's model.", table: .settings)) : Text(verbatim: ""))
                    if hasDelegateFallbacks {
                        FallbackModelsSettings(
                            title: AppLocalization.string("Delegate fallback models", table: .settings),
                            caption: AppLocalization.string("If a subagent's model fails, Hermes tries these in order. A subagent on the chat's model can use the chat's fallbacks; one on its own delegate model or route gets none unless these are its own.", table: .settings),
                            offersInherit: true,
                            keptModels: keptModels,
                            kept: keptDelegateFallbacks,
                            loadModels: loadModels,
                            load: loadDelegateFallbacks,
                            save: saveDelegateFallbacks
                        )
                    }
                    DelegationPauseSettings(kept: keptDelegationPaused, load: loadDelegationPaused, save: setDelegationPaused)
                }
            ),
            sections: sections,
            loadSchema: loadSchema,
            keptSchema: keptSchema
        )
        .onAppear { if schema == nil { schema = keptSchema() } }
        .task {
            async let loadedOptions = loadOptions()
            async let loadedSchema = loadSchema()
            let (nextOptions, nextSchema) = await (loadedOptions, loadedSchema)
            options = nextOptions
            if !nextSchema.isEmpty { schema = nextSchema }
        }
    }
}

/// 服务器配置值 → 英文显示名（走 String Catalog 翻译）；未收录的动态值原样显示。
/// 值本身绝不能翻译：它们会原样写回 Hermes 配置。
/// Context engine as Hermes runs it: a profile an older Conduit saved as
/// "default" (or "custom") has no such engine, so Hermes runs its built-in
/// compressor, and the row says so.
enum ContextEngineChoice {
    static func shown(_ key: String, _ value: String) -> String {
        key == "context.engine" && (value == "default" || value == "custom") ? "compressor" : value
    }
}

enum ProfileConfigValueDisplay {
    static let optionValueDisplay: [String: [String: String]] = [
        "approvals.mode": ["manual": "Manual", "smart": "Smart", "off": "Off"],
        "code_execution.mode": ["project": "Project", "strict": "Strict"],
        "agent.image_input_mode": ["auto": "Automatic", "native": "Native images", "text": "Text only"],
        "agent.service_tier": ["normal": "Off", "fast": "Always", "auto": "Start of each turn", "cold": "First turn only", "ultrafast": "Ultrafast"],
        "updates.non_interactive_local_changes": ["stash": "Keep them", "discard": "Throw them away"],
        "display.personality": [
            "": "Default", "helpful": "Helpful", "concise": "Concise", "technical": "Technical",
            "creative": "Creative", "teacher": "Teacher", "kawaii": "Kawaii", "catgirl": "Catgirl",
            "pirate": "Pirate", "shakespeare": "Shakespeare", "surfer": "Surfer", "noir": "Noir",
            "uwu": "uwu", "philosopher": "Philosopher", "hype": "Hype",
        ],
    ]

    static func label(forFieldKey key: String, _ value: String) -> String {
        if value.isEmpty { return AppLocalization.string("Default") }
        if let mapped = optionValueDisplay[key]?[value] {
            return AppLocalization.string(String.LocalizationValue(mapped))
        }
        return value
    }
}

struct ProfileConfigSettingsPage: View {
    let title: String
    let subtitle: String
    let fields: [ProfileSettingField]
    let load: ([String]) async -> [String: ProfileSettingValue]
    /// The values Hermes gave last time, kept on the phone: the page opens
    /// on them while it asks again (#1533). Nil when none are kept.
    var keptValues: (([String]) -> [String: ProfileSettingValue]?)? = nil
    let save: (String, ProfileSettingValue) async -> Bool
    var optionOverrides: [String: [String]] = [:]
    /// Names the fields' card when other sections share the page.
    var fieldsHeader: String? = nil
    var leadingSection: AnyView? = nil
    var trailingSection: AnyView? = nil
    /// More titled cards after the fields' card, loaded and saved with it.
    var sections: [ProfileSettingSection] = []
    /// The gateway's config schema, which hides settings this Hermes lacks
    /// and fills in runtime choices.
    var loadSchema: (() async -> ProfileConfigSchema)? = nil
    /// The schema last read, kept on the phone; a page with a schema opens
    /// on its kept values only with it, so no row comes or goes when
    /// Hermes answers.
    var keptSchema: (() -> ProfileConfigSchema?)? = nil
    /// Choices a field gains beyond its schema's, loaded with the page.
    var loadExtraOptions: (() async -> [String: [String]])? = nil
    var keptExtraOptions: (() -> [String: [String]]?)? = nil
    /// Changing it reloads the extra choices.
    var extraOptionsRefresh = 0

    @State private var extraOptions: [String: [String]] = [:]
    @State private var values: [String: ProfileSettingValue] = [:]
    @State private var drafts: [String: String] = [:]
    @State private var schema = ProfileConfigSchema()
    @State private var loading = true
    @State private var savingKey: String?
    /// Each field's last save problem, shown in its own card.
    @State private var fieldErrors: [String: String] = [:]
    /// The field whose save just landed, for a brief "Saved".
    @State private var savedKey: String?
    @State private var savedToken = UUID()
    /// Fields changed here since Hermes was last asked (saved, or typed
    /// in): its answer, read before the change, leaves them as they are.
    @State private var changedKeys: Set<String> = []
    @FocusState private var focusedKey: String?

    /// How long "Saved" stays up after a save lands.
    private static let savedConfirmationDuration: Duration = .seconds(2)
    /// The card whose header Settings search moved VoiceOver to.
    @AccessibilityFocusState private var focusedCard: Int?
    @Environment(\.settingsScopes) private var scopes

    var body: some View {
        SettingsDetailContainer(saysScope: true) {
            if let leadingSection { leadingSection }
            if !subtitle.isEmpty {
                Text(subtitle).scaledFont(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16)
            }
            if loading {
                ProgressView("Loading profile settings…").frame(maxWidth: .infinity, minHeight: 180)
            } else {
                ForEach(cards) { card in
                    fieldsCard(card)
                }
            }
            if let trailingSection { trailingSection }
        }
        .navigationTitle(title)
        // What it showed last time, before the first frame; Hermes'
        // answer follows.
        .onAppear(perform: showKept)
        .task { await reload() }
        // Also the first load. A newer refresh cancels an older one, so a
        // slow read for the previous model can't land last.
        .task(id: extraOptionsRefresh) {
            let options = await loadExtras()
            guard !Task.isCancelled else { return }
            extraOptions = options
        }
    }

    private struct FieldsCard: Identifiable {
        let id: Int
        let title: String?
        let symbol: String
        let fields: [ProfileSettingField]
    }

    /// The fields' card, then each extra section, with the settings this
    /// gateway's schema lacks taken out and empty cards dropped.
    private var cards: [FieldsCard] {
        let all: [(title: String?, symbol: String, fields: [ProfileSettingField])] =
            [(title: fieldsHeader, symbol: "gearshape.2", fields: fields)]
            + sections.map { (title: $0.title, symbol: $0.symbol, fields: $0.fields) }
        return all.enumerated().compactMap { index, card -> FieldsCard? in
            let shown = card.fields.compactMap { $0.resolved(with: schema) }
            return shown.isEmpty ? nil : FieldsCard(id: index, title: card.title, symbol: card.symbol, fields: shown)
        }
    }

    private var allFields: [ProfileSettingField] { fields + sections.flatMap(\.fields) }

    /// One card of rows, a hairline between them, each setting's name and
    /// what it does beside its control.
    private func fieldsCard(_ card: FieldsCard) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = card.title {
                SettingsSectionHeader(title: title, symbol: card.symbol, tint: .conduitAura)
                    .accessibilityFocused($focusedCard, equals: card.id)
            }
            // Config fields are always the profile's, on Hermes.
            if let scopes, scopes.page != .profile {
                SettingsScopeLabel(scope: .profile, text: scopes.label(.profile))
                    .padding(.horizontal, 16)
            }
            VStack(spacing: 0) {
                ForEach(Array(card.fields.enumerated()), id: \.element.id) { index, field in
                    fieldRow(field)
                        .padding(16)
                        .overlay(alignment: .top) {
                            if index > 0 { V2RowDivider(leadingInset: 16) }
                        }
                        // Settings search lands on a field's row.
                        .settingsSearchAnchor(field.label)
                }
            }
            .settingsCard()
        }
        .settingsSearchAnchor(card.title) { focusedCard = card.id }
    }

    @ViewBuilder
    private func fieldRow(_ field: ProfileSettingField) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch field.control {
            case .toggle(let defaultValue):
                Toggle(isOn: Binding(get: { boolValue(field.key, defaultValue: defaultValue) }, set: { save(field, value: .bool($0)) })) {
                    fieldLabel(field)
                }
                .tint(.conduitAccent).disabled(savingKey != nil)
            case .textToggle(let onValue, let offValue, let defaultValue):
                Toggle(isOn: Binding(
                    get: { textValue(field.key, defaultValue: defaultValue ? onValue : offValue) != offValue },
                    set: { save(field, value: .text($0 ? onValue : offValue)) }
                )) {
                    fieldLabel(field)
                }
                .tint(.conduitAccent).disabled(savingKey != nil)
            case .options(let options, let defaultValue):
                fieldLabel(field)
                // A runtime list that came back empty falls back to the schema's.
                let baseChoices = optionOverrides[field.key].flatMap { $0.isEmpty ? nil : $0 } ?? options
                let choices = baseChoices + (extraOptions[field.key] ?? []).filter { !baseChoices.contains($0) }
                let selectedValue = ContextEngineChoice.shown(field.key, textValue(field.key, defaultValue: defaultValue))
                let displayedValue = selectedValue
                Menu {
                    ForEach(choices, id: \.self) { option in
                        Button(ProfileConfigValueDisplay.label(forFieldKey: field.key, option)) { save(field, value: .text(option)) }
                    }
                } label: {
                    HStack { Text(ProfileConfigValueDisplay.label(forFieldKey: field.key, displayedValue)); Spacer(); Image(systemName: "chevron.up.chevron.down").foregroundStyle(.secondary) }
                        .scaledFont(.subheadline.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 44)
                }
                .disabled(savingKey != nil || choices.isEmpty).conduitGlassControl(cornerRadius: 14)
                .accessibilityLabel(Text(field.label))
                .accessibilityValue(Text(ProfileConfigValueDisplay.label(forFieldKey: field.key, displayedValue)))
                if choices.isEmpty { Text("No configured choices are available.").scaledFont(.caption).foregroundStyle(.secondary) }
            case .labeledOptions(let options, let defaultValue):
                fieldLabel(field)
                let selectedValue = textValue(field.key, defaultValue: defaultValue)
                let displayedValue = options.first(where: { $0.value == selectedValue })?.label ?? selectedValue
                Menu {
                    ForEach(options, id: \.value) { option in
                        Button(option.label) { save(field, value: .text(option.value)) }
                    }
                } label: {
                    HStack { Text(displayedValue); Spacer(); Image(systemName: "chevron.up.chevron.down").foregroundStyle(.secondary) }
                        .scaledFont(.subheadline.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 44)
                }
                .disabled(savingKey != nil || options.isEmpty).conduitGlassControl(cornerRadius: 14)
                .accessibilityLabel(Text(field.label))
                .accessibilityValue(Text(displayedValue))
            case .text(let defaultValue):
                fieldLabel(field)
                textEditor(field, defaultValue: defaultValue, keyboard: .default)
            case .number(let defaultValue):
                fieldLabel(field)
                textEditor(field, defaultValue: ProfileSettingValue.numberText(defaultValue), keyboard: .decimalPad)
            case .stringList:
                fieldLabel(field)
                listEditor(field)
            case .timeZone:
                fieldLabel(field)
                textEditor(field, defaultValue: "", keyboard: .asciiCapable, placeholder: AppLocalization.string("Server's local time", table: .settings))
                timeZoneShortcuts(field)
            }
            saveStatus(field)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A setting's name over what it does.
    private func fieldLabel(_ field: ProfileSettingField) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(field.label)
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            Text(field.help)
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Saving…, a brief Saved, or what went wrong, under the field it is about.
    @ViewBuilder
    private func saveStatus(_ field: ProfileSettingField) -> some View {
        if savingKey == field.key {
            HStack { ProgressView().controlSize(.small); Text("Saving…").scaledFont(.caption).foregroundStyle(.secondary) }
        } else if let message = fieldErrors[field.key] {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .scaledFont(.footnote)
                .foregroundStyle(.red)
        } else if savedKey == field.key {
            Label(AppLocalization.string("Saved"), systemImage: "checkmark.circle.fill")
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.green)
                .transition(.opacity)
        }
    }

    private func textEditor(_ field: ProfileSettingField, defaultValue: String, keyboard: UIKeyboardType, placeholder: String? = nil) -> some View {
        AdaptiveStack(spacing: 8) {
            TextField(placeholder ?? field.label, text: Binding(
                get: { drafts[field.key] ?? textValue(field.key, defaultValue: defaultValue) },
                set: {
                    drafts[field.key] = $0
                    changedKeys.insert(field.key)
                    fieldErrors[field.key] = nil
                }
            ))
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(keyboard)
                .focused($focusedKey, equals: field.key)
                .submitLabel(.done)
                .onSubmit { saveDraft(field, defaultValue: defaultValue) }
                .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 44).conduitGlassSurface(cornerRadius: 14)
                // VoiceOver names the field, not its placeholder.
                .accessibilityLabel(Text(field.label))
            Button("Save") { saveDraft(field, defaultValue: defaultValue) }
                .buttonStyle(.settingsPrimary).disabled(savingKey != nil)
                .accessibilityLabel(Text(AppLocalization.string("Save \(field.label)", table: .settings)))
        }
    }

    /// One entry per line; blank lines are dropped on save.
    private func listEditor(_ field: ProfileSettingField) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            TextField(field.label, text: Binding(
                get: { drafts[field.key] ?? textValue(field.key, defaultValue: "") },
                set: {
                    drafts[field.key] = $0
                    changedKeys.insert(field.key)
                }
            ), axis: .vertical)
                .lineLimit(3...8)
                .scaledFont(.subheadline.monospaced())
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: 44).conduitGlassSurface(cornerRadius: 14)
            Button("Save") {
                let raw = drafts[field.key] ?? textValue(field.key, defaultValue: "")
                save(field, value: .list(Self.listEntries(raw)))
            }
            .buttonStyle(.settingsPrimary).disabled(savingKey != nil)
            .accessibilityLabel(Text(AppLocalization.string("Save \(field.label)", table: .settings)))
        }
    }

    nonisolated static func listEntries(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// One tap to this iPhone's zone, or back to the server's own time.
    @ViewBuilder
    private func timeZoneShortcuts(_ field: ProfileSettingField) -> some View {
        let saved = textValue(field.key, defaultValue: "")
        let device = TimeZone.current.identifier
        VStack(alignment: .leading, spacing: 6) {
            if !ProfileTimeZone.matches(saved, device), case .identifier(let id) = ProfileTimeZone.resolve(device) {
                Button {
                    drafts[field.key] = id
                    commitText(field, value: id)
                } label: {
                    Label(AppLocalization.string("Use this iPhone's time zone (\(id))"), systemImage: "location")
                        .scaledFont(.subheadline.weight(.medium))
                }
                .disabled(savingKey != nil)
            }
            if !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    drafts[field.key] = ""
                    commitText(field, value: "")
                } label: {
                    Label(AppLocalization.string("Use the server's local time", table: .settings), systemImage: "server.rack")
                        .scaledFont(.subheadline.weight(.medium))
                }
                .disabled(savingKey != nil)
            }
        }
        .buttonStyle(.borderless)
        .tint(.conduitAccent)
    }

    private func saveDraft(_ field: ProfileSettingField, defaultValue: String) {
        // Return in a field while a save is on its way: the buttons are
        // disabled, and this waits the same way.
        guard savingKey == nil else { return }
        let raw = drafts[field.key] ?? textValue(field.key, defaultValue: defaultValue)
        switch field.control {
        case .number:
            guard let number = ProfileSettingValue.parseNumber(raw) else {
                fieldErrors[field.key] = AppLocalization.string("Enter a valid number for \(field.label).", table: .settings)
                return
            }
            focusedKey = nil
            save(field, value: .number(number))
        case .timeZone:
            guard let value = ProfileTimeZone.resolve(raw).storedValue else {
                fieldErrors[field.key] = AppLocalization.string("That isn't a time zone name. Use one like America/Toronto or Europe/Paris, or leave it blank for the server's local time.", table: .settings)
                return
            }
            drafts[field.key] = value
            commitText(field, value: value)
        default:
            commitText(field, value: raw)
        }
    }

    private func commitText(_ field: ProfileSettingField, value: String) {
        focusedKey = nil
        save(field, value: .text(value))
    }

    /// Once: a page that comes back keeps what it shows while it asks again.
    private func showKept() {
        guard loading, let kept = keptValues?(allFields.map(\.key)) else { return }
        if loadSchema != nil {
            guard let schemaKept = keptSchema?() else { return }
            schema = schemaKept
        }
        if let options = keptExtraOptions?() { extraOptions = options }
        values = kept
        for field in allFields { drafts[field.key] = kept[field.key]?.textValue }
        loading = false
    }

    private func reload() async {
        // A save still in flight keeps its field: the answer may be read
        // before it lands.
        changedKeys = savingKey.map { [$0] } ?? []
        let fields = allFields
        async let valuesRequest = load(fields.map(\.key))
        let answeredSchema = await loadSchema?() ?? ProfileConfigSchema()
        let answered = await valuesRequest
        schema = answeredSchema
        let changes = Self.answerChanges(
            answered, keys: fields.map(\.key), changedHere: changedKeys, typingIn: focusedKey,
            values: values, drafts: drafts
        )
        for (key, value) in changes.values { values[key] = value }
        for (key, draft) in changes.drafts { drafts[key] = draft }
        loading = false
    }

    /// What Hermes' answer changes on the page (#1533): only the fields it
    /// changed redraw, a field changed here since it was asked keeps its
    /// choice, and the one being typed in keeps its text.
    nonisolated static func answerChanges(
        _ answered: [String: ProfileSettingValue],
        keys: [String],
        changedHere: Set<String>,
        typingIn focusedKey: String?,
        values: [String: ProfileSettingValue],
        drafts: [String: String]
    ) -> (values: [String: ProfileSettingValue?], drafts: [String: String?]) {
        var changes: (values: [String: ProfileSettingValue?], drafts: [String: String?]) = ([:], [:])
        for key in keys where !changedHere.contains(key) {
            if values[key] != answered[key] { changes.values[key] = .some(answered[key]) }
            if focusedKey != key, drafts[key] != answered[key]?.textValue {
                changes.drafts[key] = .some(answered[key]?.textValue)
            }
        }
        return changes
    }

    private func loadExtras() async -> [String: [String]] {
        await loadExtraOptions?() ?? [:]
    }

    private func save(_ field: ProfileSettingField, value: ProfileSettingValue) {
        // One save at a time: an older one failing after a newer one landed
        // would put back the value from before both.
        guard savingKey == nil else { return }
        let previous = values[field.key]
        values[field.key] = value
        changedKeys.insert(field.key)
        fieldErrors[field.key] = nil
        if savedKey == field.key { savedKey = nil }
        savingKey = field.key
        Task {
            guard await save(field.key, value) else {
                values[field.key] = previous
                fieldErrors[field.key] = AppLocalization.string("Could not save \(field.label).")
                savingKey = nil
                return
            }
            savingKey = nil
            let token = UUID()
            savedToken = token
            withAnimation { savedKey = field.key }
            try? await Task.sleep(for: Self.savedConfirmationDuration)
            guard savedToken == token else { return }
            withAnimation { savedKey = nil }
        }
    }

    private func boolValue(_ key: String, defaultValue: Bool) -> Bool { values[key]?.boolValue ?? defaultValue }
    private func textValue(_ key: String, defaultValue: String) -> String { values[key]?.textValue ?? defaultValue }
}

private struct GatewaySettingsDetail: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    let title: String
    let snapshot: SettingsSnapshot
    let reconnect: () async -> Bool
    let disconnect: () -> Void
    let close: () -> Void
    let saveCloudflareAccess: (String, String) -> Void
    let removeCloudflareAccess: () -> Void
    let saveCustomHeaders: ([CustomHeader]) -> Void
    @State private var customHeaders: [CustomHeader]
    @State private var showCustomHeaders = false
    @State private var showClientCertificate = false
    @State private var clientCertificate: ClientCertificateSummary?
    @State private var reconnecting = false
    @State private var cloudflareEnabled: Bool
    @State private var clientID: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var clientSecret = ""
    @State private var confirmingRestart = false
    @State private var pairingComputer = false

    init(title: String, snapshot: SettingsSnapshot, reconnect: @escaping () async -> Bool, disconnect: @escaping () -> Void, close: @escaping () -> Void, saveCloudflareAccess: @escaping (String, String) -> Void, removeCloudflareAccess: @escaping () -> Void, customHeaders: [CustomHeader], saveCustomHeaders: @escaping ([CustomHeader]) -> Void) {
        self.title = title; self.snapshot = snapshot; self.reconnect = reconnect; self.disconnect = disconnect; self.close = close
        self.saveCloudflareAccess = saveCloudflareAccess; self.removeCloudflareAccess = removeCloudflareAccess
        self.saveCustomHeaders = saveCustomHeaders
        _customHeaders = State(initialValue: customHeaders)
        _cloudflareEnabled = State(initialValue: snapshot.cloudflareAccess != nil)
        _clientID = State(initialValue: snapshot.cloudflareAccess?.clientID ?? "")
    }
    private var statusText: String {
        if appState.isConnected { return AppLocalization.string("Connected") }
        return appState.showsRecoveringConnection ? AppLocalization.string("Connecting…") : AppLocalization.string("Disconnected")
    }
    private var statusColor: Color {
        appState.isConnected ? .green : (appState.showsRecoveringConnection ? .orange : .red)
    }
    var body: some View {
        SettingsDetailContainer(saysScope: true) {
            ConduitSettingsSection(title: AppLocalization.string("Connection"), symbol: "radio", tint: .conduitAura) {
                SettingsMetricRow(label: AppLocalization.string("Server", table: .settings), value: snapshot.server ?? "—", lineLimit: 1)
                // The live state, as the Settings row reads it: the snapshot
                // is taken once when Settings opens, so a copy of it here
                // said Disconnected again after a Reconnect (issue 3588).
                SettingsMetricRow(label: AppLocalization.string("Status"), value: statusText, valueColor: statusColor, statusDot: statusColor)
                Button { Task { reconnecting = true; _ = await reconnect(); reconnecting = false } } label: { Label(reconnecting ? AppLocalization.string("Reconnecting…") : AppLocalization.string("Reconnect"), systemImage: "arrow.clockwise").frame(maxWidth: .infinity).padding(.vertical, 6).frame(minHeight: 44) }
                    .disabled(reconnecting).conduitGlassControl(cornerRadius: 16, tint: .conduitAura.opacity(0.12))
                Button { confirmingRestart = true } label: { Label("Restart Gateway", systemImage: "restart").frame(maxWidth: .infinity).padding(.vertical, 6).frame(minHeight: 44) }
                    .disabled(snapshot.server == nil || !appState.canRestartGateway)
                    .conduitGlassControl(cornerRadius: 16, tint: .orange.opacity(0.12))
                    .accessibilityIdentifier("settings.gateway.restart")
                GatewayRestartStatusView()
                Text("Reconnect only reconnects Conduit. Restart Gateway restarts Hermes' gateway on your host.")
                    .scaledFont(.footnote).foregroundStyle(.secondary)
                // The gateway's state, connectors, last connection and logs,
                // which the chat header used to open.
                // Open while disconnected too: that's when its logs, traces
                // and device reports are needed most.
                NavigationLink {
                    GatewayDiagnosticsSheet(placement: .settings)
                        .v2TabBarClearance()
                } label: {
                    SettingsLinkRow(title: AppLocalization.string("Diagnostics & logs"))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.gateway.diagnostics")
            }
            // Update Hermes on the host, as Hermes Desktop updates the
            // backend it's connected to.
            if snapshot.server != nil {
                HermesUpdateSection()
            }
            // Conduit on a Windows PC or Mac signs in with this phone's
            // sign-ins, sealed to it (ComputerPairing.swift).
            ConduitSettingsSection(title: PairComputerText.title, symbol: "desktopcomputer", tint: .conduitAura) {
                Text(verbatim: PairComputerText.intro)
                    .scaledFont(.footnote).foregroundStyle(.secondary)
                Button(PairComputerText.title) { pairingComputer = true }
                    .buttonStyle(.settings)
                    .accessibilityIdentifier("settings.gateway.pairComputer")
                Link(destination: OtherAppOffer.desktopURL) {
                    HStack {
                        Text(AppLocalization.string("Get Conduit for desktop", table: .settings))
                        Spacer()
                        Image(systemName: "arrow.up.right.square").scaledFont(.caption).foregroundStyle(.conduitTertiary)
                    }
                }
                .accessibilityIdentifier("settings.gateway.getDesktop")
            }
            ConduitSettingsSection(title: "Cloudflare Access", symbol: "shield.lefthalf.filled", tint: .conduitAccent) {
                Toggle("Use service token", isOn: Binding(get: { cloudflareEnabled }, set: { enabled in
                    withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { cloudflareEnabled = enabled }
                    if !enabled { clientSecret = ""; removeCloudflareAccess() }
                }))
                if cloudflareEnabled {
                    TextField("Client ID", text: $clientID).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                    SecureField("Client Secret", text: $clientSecret).textFieldStyle(.roundedBorder)
                    Button("Save token") { saveCloudflareAccess(clientID, clientSecret); clientSecret = "" }
                        .buttonStyle(.settingsPrimary)
                    Text("The secret is stored only in Keychain. Reconnect after changing it.")
                        .scaledFont(.footnote).foregroundStyle(.secondary)
                }
            }
            ConduitSettingsSection(title: AppLocalization.string("Extra headers"), symbol: "list.bullet.rectangle", tint: .conduitAccent) {
                Text(AppLocalization.string("For reverse proxies such as Pangolin, Traefik, or nginx that check a header. Sent only to this server, over HTTPS.", table: .settings))
                    .scaledFont(.footnote).foregroundStyle(.secondary)
                let configured = CustomHeaderPolicy.sendable(customHeaders)
                ForEach(configured) { header in
                    SettingsMetricRow(label: header.name, value: "••••••", lineLimit: 1)
                }
                Button(configured.isEmpty ? AppLocalization.string("Add headers", table: .settings) : AppLocalization.string("Edit headers", table: .settings)) { showCustomHeaders = true }
                    .disabled(snapshot.server == nil)
                    .accessibilityIdentifier("gateway.extra-headers")
                Text(AppLocalization.string("Reconnect after changing them.", table: .settings))
                    .scaledFont(.footnote).foregroundStyle(.secondary)
            }
            ConduitSettingsSection(title: AppLocalization.string("Client certificate"), symbol: "person.badge.key", tint: .conduitAccent) {
                Text(AppLocalization.string("For a proxy that asks for a client certificate (mTLS). Conduit presents it only to this address, over HTTPS, and keeps it in Keychain."))
                    .scaledFont(.footnote).foregroundStyle(.secondary)
                if let clientCertificate {
                    ClientCertificateSummaryView(summary: clientCertificate)
                }
                Button(clientCertificate == nil ? AppLocalization.string("Choose Certificate…") : AppLocalization.string("Change certificate")) { showClientCertificate = true }
                    .disabled(snapshot.server == nil)
                    .accessibilityIdentifier("gateway.client-certificate")
            }
            Button(role: .destructive) { disconnect(); close() } label: { Label(AppLocalization.string("Sign Out of This Dashboard"), systemImage: "rectangle.portrait.and.arrow.right").frame(maxWidth: .infinity).padding(.vertical, 6).frame(minHeight: 48) }
                .conduitGlassControl(cornerRadius: 18, tint: .red.opacity(0.18))
        }
        .navigationTitle(title)
        .gatewayRestartConfirmation(isPresented: $confirmingRestart)
        .sheet(isPresented: $pairingComputer) {
            PairComputerSheet()
                .environmentObject(appState)
        }
        .onAppear { clientCertificate = ClientCertificateStore.shared.summary(forServerURL: snapshot.server ?? "") }
        .sheet(isPresented: $showClientCertificate) {
            ClientCertificateSheet(serverURL: snapshot.server ?? "") {
                clientCertificate = ClientCertificateStore.shared.summary(forServerURL: snapshot.server ?? "")
            }
        }
        .sheet(isPresented: $showCustomHeaders) {
            CustomHeadersEditorSheet(serverURL: snapshot.server ?? "", headers: customHeaders) { headers in
                saveCustomHeaders(headers)
                customHeaders = headers.filter { !$0.trimmedName.isEmpty || !$0.value.isEmpty }
            }
        }
    }
}

private struct AppearanceSettingsDetail: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let theme: ThemePreference
    let saveTheme: (ThemePreference) -> Void
    @AppStorage("conduit.ipadPersistentSidebar") private var iPadPersistentSidebar = false
    @AppStorage(V2ShellPreference.key) private var usesV2 = V2ShellPreference.defaultValue
    @AppStorage(V2MainButtonPreference.key) private var mainButtonNewChat = V2MainButtonPreference.defaultValue
    @ObservedObject private var tabLayout = V2TabLayoutStore.shared
    @State private var showsTabsOrder = false
    @AppStorage(V2ChatListPreference.key) private var chatListBeside = V2ChatListPreference.defaultValue
    @AppStorage(SavedChatWindows.enabledKey) private var reopenChatWindows = true
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @AppStorage(V2SessionsBarPreferences.Profiles.key) private var sessionsBarProfiles = V2SessionsBarPreferences.Profiles.defaultValue
    @AppStorage(V2SessionsBarPreferences.showsProjectsKey) private var sessionsBarProjects = V2SessionsBarPreferences.showsProjectsDefault
    @AppStorage(ChatVoiceButtonAction.key) private var chatVoiceButton = ChatVoiceButtonAction.defaultValue.rawValue
    @AppStorage(ProjectChatsInChats.key) private var projectChats = ProjectChatsInChats.defaultValue
    @AppStorage(GroupChatsInChats.key) private var groupChatsInChats = GroupChatsInChats.defaultValue
    @AppStorage(ConduitAccent.storageKey) private var accentChoice = ConduitAccent.defaultValue
    @AppStorage(ConduitBackdropMotionPolicy.preferenceKey) private var backdropDrift = ConduitBackdropMotionPolicy.preferenceDefault
    @State private var selected: ThemePreference
    @State private var isChangingIcon = false
    init(theme: ThemePreference, saveTheme: @escaping (ThemePreference) -> Void) { self.theme = theme; self.saveTheme = saveTheme; _selected = State(initialValue: theme) }
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    var body: some View {
        SettingsDetailContainer(saysScope: true) {
            ConduitSettingsSection(title: AppLocalization.string("Theme"), symbol: "circle.lefthalf.filled", tint: .conduitAccent) {
                Text("Choose how Conduit appears across this device.").scaledFont(.footnote).foregroundStyle(.secondary)
                Picker("Theme", selection: Binding(get: { selected }, set: {
                    selected = $0
                    Haptics.selection()
                    saveTheme($0)
                })) {
                    Text("Dark").tag(ThemePreference.dark); Text("Light").tag(ThemePreference.light); Text("System").tag(ThemePreference.system)
                }.pickerStyle(.segmented)
            }
            ConduitSettingsSection(title: AppLocalization.string("Accent color", table: .settings), symbol: "paintpalette", tint: .conduitAccent) {
                Text("Choose the color of your own messages and Conduit’s highlights.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                AccentColorPicker(selection: $accentChoice)
            }
            ConduitSettingsSection(title: AppLocalization.string("Avatar shape", table: .settings), symbol: "app", tint: .conduitAccent) {
                Text(AppLocalization.string("Choose the shape of bot and profile pictures and group chat icons. People’s own pictures stay round.", table: .settings))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                Picker(AppLocalization.string("Avatar shape", table: .settings), selection: Binding(
                    get: { BotFaceStyleSetting.shared.style },
                    set: {
                        Haptics.selection()
                        BotFaceStyleSetting.shared.style = $0
                    }
                )) {
                    ForEach(BotFaceStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.faceShape")
            }
            WindowBackgroundSettingsSection()
            ConduitSettingsSection(title: AppLocalization.string("Moving background"), symbol: "wind", tint: .conduitAccent) {
                Toggle("Moving background", isOn: $backdropDrift)
                    .tint(.conduitAccent)
                Text("The soft glows behind your chats drift slowly. Turn this off to keep them still, which can help a Mac or an older device stay smooth. Reduce Motion and Low Power Mode keep them still too. Only the Glow window background moves.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
            ConduitSettingsSection(title: AppLocalization.string("App language"), symbol: "globe", tint: .conduitAccent) {
                Text("Choose the language Conduit’s interface uses. Speech, transcription, and provider language settings are unaffected.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                // System Default plus two languages fit a segmented control;
                // more languages get the settings menu row.
                if AppLanguage.selectable.count <= 3 {
                    Picker("App language", selection: Binding(get: { appLanguage.selection }, set: {
                        Haptics.selection()
                        appLanguage.select($0)
                    })) {
                        ForEach(AppLanguage.selectable) { language in
                            Text(verbatim: language.displayName).tag(language)
                        }
                    }
                    .pickerStyle(.segmented)
                } else {
                    ConduitMenuPicker(
                        value: appLanguage.selection,
                        choices: AppLanguage.selectable.map { (id: $0, title: $0.displayName) },
                        onSelect: { language in
                            Haptics.selection()
                            appLanguage.select(language)
                        }
                    ) {
                        Text("Language").foregroundStyle(.secondary)
                    }
                }
            }
            ConduitSettingsSection(title: AppLocalization.string("App icon", table: .settings), symbol: "app.badge", tint: .conduitAura) {
                Text("Choose the icon shown on your Home Screen.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    ForEach(AppIconChoice.allCases) { choice in
                        Button {
                            Task {
                                isChangingIcon = true
                                let changed = await appState.selectAppIcon(choice)
                                isChangingIcon = false
                                changed ? Haptics.success() : Haptics.error()
                            }
                        } label: {
                            VStack(spacing: 8) {
                                Image(choice.previewAssetName)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 64, height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                                HStack(spacing: 4) {
                                    Text(choice.title)
                                        .multilineTextAlignment(.center)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if appState.appIconChoice == choice {
                                        Image(systemName: "checkmark.circle.fill")
                                    }
                                }
                                .scaledFont(.caption.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .foregroundStyle(appState.appIconChoice == choice ? Color.conduitAccent : .primary)
                            .conduitGlassSurface(
                                cornerRadius: 18,
                                tint: appState.appIconChoice == choice ? .conduitAccent.opacity(0.14) : .clear
                            )
                            // The whole tile selects the icon: the tile's
                            // padding and the space beside the title are part
                            // of the hit region by declaration.
                            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(isChangingIcon)
                        .accessibilityIdentifier("appearance.appIcon.\(choice.rawValue)")
                        .accessibilityLabel("Use \(choice == .mark ? choice.title : choice.title.lowercased()) app icon")
                        .accessibilityAddTraits(appState.appIconChoice == choice ? .isSelected : [])
                    }
                }
            }

            // The gold button beside V2's tabs: voice, or New chat for
            // people who'd rather not talk. A chat keeps its voice button.
            if usesV2 {
                // The bar's order, the tabs it leaves out, the pages added
                // as tabs and so the tab Conduit opens on (issue 2084).
                ConduitSettingsSection(title: AppLocalization.string("Tabs", table: .settings), symbol: "dock.rectangle", tint: .conduitAccent) {
                    Text(AppLocalization.string("Choose the order of the tabs, hide the ones you don't use, and add Pulse, Artifacts, Live Pages or Code as tabs. Conduit opens on the first tab. Applies on iPhone, iPad and Mac.", table: .settings))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                    Button {
                        Haptics.selection()
                        showsTabsOrder = true
                    } label: {
                        HStack(spacing: 8) {
                            Text(AppLocalization.string("Edit Tabs", table: .settings))
                            Spacer(minLength: 8)
                            Text(tabLayout.tabs.map(\.title).formatted(.list(type: .and, width: .narrow).locale(AppLocalization.formattingLocale)))
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            SettingsChevron()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.tabs.edit")
                    .sheet(isPresented: $showsTabsOrder) { V2TabsOrderSheet() }
                }

                ConduitSettingsSection(title: AppLocalization.string("Main button"), symbol: "circle.circle.fill", tint: .conduitAccent) {
                    Text("Choose what the round button beside the tabs does. The other one moves to the top bar, and a chat keeps its voice button.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                    Picker("Main button", selection: Binding(get: { mainButtonNewChat }, set: {
                        Haptics.selection()
                        mainButtonNewChat = $0
                    })) {
                        Text("Voice").tag(false)
                        Text("New Chat").tag(true)
                    }
                    .pickerStyle(.segmented)
                }

                ConduitSettingsSection(title: AppLocalization.string("Sessions bar", table: .settings), symbol: "rectangle.topthird.inset.filled", tint: .conduitAccent) {
                    Text("Choose what the bar above Chats, Tasks and Settings shows. Current only keeps the active profile's name, so switching takes one more tap; tapping it still opens the profiles list. Applies on iPhone, iPad and Mac.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                    Picker("Profiles", selection: $sessionsBarProfiles) {
                        Text("All").tag(V2SessionsBarPreferences.Profiles.all)
                        Text("Current only").tag(V2SessionsBarPreferences.Profiles.currentOnly)
                    }
                    .pickerStyle(.segmented)
                    Toggle("Projects", isOn: Binding(
                        get: { sessionsBarProjects },
                        set: { on in
                            sessionsBarProjects = on
                            // Turning it off takes a stored Projects page with
                            // it here too, so turning it back on while the
                            // list isn't drawing still starts on Sessions.
                            if !on { V2SessionsBarControls.clearStoredProjectsPage() }
                        }
                    ))
                        .tint(.conduitAccent)
                }

                // The composer's mic, keyboard up or down (issue 4082). A
                // profile can choose its own in Settings > Voice.
                ConduitSettingsSection(title: AppLocalization.string("Chat voice button"), symbol: "mic.circle", tint: .conduitAccent) {
                    // A Mac calls from the chat's header (issue 1534).
                    if ChatVoiceButtonAction.liveCallInHeader() {
                        Text("Choose what the mic in a chat's message box does. A live call is the call button in the chat's top bar. Each profile can choose its own in Voice settings.")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Choose what the mic in a chat's message box does, with the keyboard up or down. A live call is always the button at the bottom right. Each profile can choose its own in Voice settings.")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    // Choices whose names run long in some languages:
                    // Settings' dropdown field, not a segmented control.
                    ConduitMenuPicker(
                        value: ChatVoiceButtonAction.resolved(profile: nil, app: chatVoiceButton),
                        choices: ChatVoiceButtonAction.offered.map { (id: $0, title: $0.title) },
                        onSelect: {
                            Haptics.selection()
                            chatVoiceButton = $0.rawValue
                        }
                    ) {
                        Text("Tap").foregroundStyle(.secondary)
                    }
                }

                // A project's chats otherwise show only on its page.
                ConduitSettingsSection(title: AppLocalization.string("Project chats"), symbol: "folder", tint: .conduitAccent) {
                    Text("Choose whether chats inside a project also appear in Chats, with the project’s name under the title. Recent shows the ones active today or yesterday. To leave some projects out, untick them in Filter > Projects.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                    Picker("Project chats", selection: Binding(get: { projectChats }, set: {
                        Haptics.selection()
                        projectChats = $0
                    })) {
                        Text("Off").tag(ProjectChatsInChats.hidden)
                        Text("Recent").tag(ProjectChatsInChats.recent)
                        Text("All").tag(ProjectChatsInChats.all)
                    }
                    .pickerStyle(.segmented)
                }

                // Issue 5660: the rooms out of Chats, without leaving them.
                ConduitSettingsSection(title: AppLocalization.string("Group Chats"), symbol: "person.3", tint: .conduitAccent) {
                    Toggle("Show in Chats", isOn: Binding(get: { groupChatsInChats }, set: {
                        Haptics.selection()
                        groupChatsInChats = $0
                    }))
                    .tint(.conduitAccent)
                    Text("Lists your group chats in Chats, under Pinned and Today. Hiding them leaves no group: they stay in Bots, and searching Chats by name still finds them.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            // Hermes' pets (petdex): the Settings bot's, and whether this
            // device shows them (BotPets).
            BotPetsSettingsSection(profile: appState.activeProfile,
                                   botTitle: appState.profileDisplayName(appState.activeProfile))

            // V2's wide windows: the list beside the open chat, or the
            // chat on its own (#1164). The chat's top bar switches it too.
            if isPad, usesV2 {
                ConduitSettingsSection(title: AppLocalization.string("Layout", table: .settings), symbol: "sidebar.left", tint: .conduitAura) {
                    Text("Choose whether Chats and Bots keep their list beside the open chat when the window is wide enough. The sidebar button at the top of a chat switches it too.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                    Picker("Chat list", selection: Binding(get: { chatListBeside }, set: {
                        Haptics.selection()
                        chatListBeside = $0
                    })) {
                        Text("Beside chat").tag(true)
                        Text("Hidden").tag(false)
                    }
                    .pickerStyle(.segmented)
                    // #1487: the list's width follows the user's drag.
                    if chatListBeside {
                        Text("Drag the line beside the list to make it wider or narrower.")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    // Issue 931: chat windows come back after a quit.
                    if supportsMultipleWindows {
                        Toggle("Reopen Chat Windows", isOn: Binding(get: { reopenChatWindows }, set: {
                            Haptics.selection()
                            // Writes the switch's own setting too, which this view follows.
                            appState.setReopenChatWindows($0)
                        }))
                        .tint(.conduitAccent)
                        Text("When Conduit opens again after you quit it, chats that had a window of their own open in it again.")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if isPad {
                ConduitSettingsSection(title: AppLocalization.string("Layout", table: .settings), symbol: "sidebar.left", tint: .conduitAura) {
                    Toggle("Persistent session sidebar", isOn: $iPadPersistentSidebar)
                        .tint(.conduitAccent)
                    Text("Keep Sessions, Cron, and Kanban visible beside the current conversation when the window is wide enough.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                    if iPadPersistentSidebar {
                        Text("Drag the line beside the list to make it wider or narrower.")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }.navigationTitle("Appearance")
    }
}

/// One swatch per preset accent (#697), then a colour of the user's own;
/// the pick redraws the app in place.
private struct AccentColorPicker: View {
    @Binding var selection: ConduitAccent
    @Environment(\.colorScheme) private var colorScheme
    /// The last colour of the user's own, kept while a preset is picked so
    /// the custom swatch reopens on it.
    @AppStorage(CustomAccentColor.lastPickKey) private var lastCustomHex = CustomAccentColor.firstPick.hex

    private var isCustom: Bool {
        if case .custom = selection { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 0) {
                ForEach(ConduitAccentChoice.allCases) { choice in
                    presetSwatch(choice)
                }
                customSwatch
            }
            .conduitFixedGlyph()
            if isCustom {
                Text("Your color is adjusted where needed so text stays readable in light and dark mode.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                AccentPreview()
            }
        }
        // A custom colour that arrives from another device is the one the
        // custom swatch reopens on too.
        .onChange(of: selection) { _, newSelection in
            if case .custom(let custom) = newSelection { lastCustomHex = custom.hex }
        }
    }

    private func presetSwatch(_ choice: ConduitAccentChoice) -> some View {
        let isSelected = selection == .preset(choice)
        let fill = choice.color(dark: colorScheme == .dark)
        return Button {
            guard !isSelected else { return }
            Haptics.selection()
            selection = .preset(choice)
        } label: {
            Circle()
                .fill(Color(uiColor: fill))
                .frame(width: 32, height: 32)
                .overlay {
                    if isSelected {
                        Image(systemName: "checkmark")
                            .scaledFont(.footnote.weight(.bold))
                            .foregroundStyle(Color(uiColor: ConduitAccentChoice.markColor(on: fill)))
                    }
                }
                .modifier(AccentSwatchFrame(isSelected: isSelected))
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(choice.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The system colour picker, its well in the swatch row. Picking in it
    /// selects the custom accent; tapping the well again reopens the pick.
    ///
    /// The system's well fills with the pick itself, which a light or dark
    /// mode may not draw: a pastel is darkened in light mode, and the well
    /// still showing the pastel read as light mode ignoring the colour
    /// (issue 4195). So the well is drawn here, a colour wheel's ring around
    /// the shade this mode draws, as the presets' swatches show theirs, and
    /// the system's picker lies over it, all but clear, to take the tap.
    private var customSwatch: some View {
        ZStack {
            Circle()
                .fill(AngularGradient(colors: Self.wheel, center: .center))
            Circle()
                .fill(Color(uiColor: customPick.swatchColor(dark: colorScheme == .dark)))
                .padding(4)
        }
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
        .overlay {
            ColorPicker(selection: customColor, supportsOpacity: false) {
                Text("Custom color")
            }
            .labelsHidden()
            // The system's well is narrower than the swatch drawn under
            // it: grown, it takes a tap anywhere on the swatch, ring
            // included.
            .scaleEffect(1.3)
            // Above the alpha a hidden view stops taking touches at.
            .opacity(0.02)
        }
        .modifier(AccentSwatchFrame(isSelected: isCustom))
        .accessibilityAddTraits(isCustom ? .isSelected : [])
    }

    /// The ring that marks the swatch as the one that opens a picker.
    private static let wheel: [Color] = [.red, .yellow, .green, .cyan, .blue, .purple, .pink, .red]

    /// The colour of the user's own: the one in force, or the last one
    /// while a preset is.
    private var customPick: CustomAccentColor {
        if case .custom(let custom) = selection { return custom }
        return CustomAccentColor(hex: lastCustomHex) ?? CustomAccentColor.firstPick
    }

    private var customColor: Binding<Color> {
        Binding(
            // The picker opens on the pick itself, so adjusting it starts
            // from what the user chose, not from the shade drawn.
            get: { Color(uiColor: UIColor(customPick.picked)) },
            set: { color in
                var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
                guard UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return }
                // The picker can hand back Display P3; stored components are sRGB.
                let srgb = CGColorSpace(name: CGColorSpace.sRGB).flatMap {
                    UIColor(color).cgColor.converted(to: $0, intent: .defaultIntent, options: nil)
                }
                if let components = srgb?.components, components.count >= 3 {
                    (red, green, blue) = (components[0], components[1], components[2])
                }
                let pick = CustomAccentColor(red: red, green: green, blue: blue)
                guard selection != .custom(pick) else { return }
                if !isCustom { Haptics.selection() }
                lastCustomHex = pick.hex
                selection = .custom(pick)
            }
        )
    }
}

/// A swatch's ring when picked, and its full-width 44 pt hit region.
private struct AccentSwatchFrame: ViewModifier {
    let isSelected: Bool

    func body(content: Content) -> some View {
        content
            .padding(4)
            .overlay {
                Circle()
                    .strokeBorder(isSelected ? Color.primary.opacity(0.55) : .clear, lineWidth: 2)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
    }
}

/// A sent message and accent text, drawn as the app will draw them, so a
/// colour of the user's own shows its adjusted shades.
private struct AccentPreview: View {
    var body: some View {
        HStack(spacing: 12) {
            Label("Highlights", systemImage: "sparkles")
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(Color.conduitAccent)
            Spacer(minLength: 8)
            Text("Your messages")
                .scaledFont(.subheadline)
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    LinearGradient(
                        colors: [.conduitUserBubble, .conduitUserBubbleShade],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
        }
        .accessibilityElement(children: .combine)
    }
}

private struct NotificationsSettingsDetail: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject private var notifications = PushNotificationService.shared
    @EnvironmentObject private var appState: AppState
    @AppStorage(PushNotificationService.relayURLDefaultsKey) private var customRelayURL: String = ""
    // Seeded from the saved value so the first render doesn't read as an
    // unsaved edit (and flash Save or the re-pair warning).
    @State private var relayDraft = UserDefaults.standard.string(forKey: PushNotificationService.relayURLDefaultsKey) ?? ""
    @State private var relayDraftInvalid = false
    @State private var pairing = false
    @State private var pairingError: String?
    /// The profile the last Pair tap was for: what it did stays on screen
    /// (a haptic alone left people unsure anything happened), for that
    /// profile only.
    @State private var pairTapProfile: String?
    /// Bumped by a pairing, so the list of paired devices reads again.
    @State private var pairedDevicesRefresh = 0
    @AppStorage(LiveTurnActivities.enabledDefaultsKey) private var liveActivitiesEnabled = true
    @AppStorage(LiveTurnActivities.computerTurnsDefaultsKey) private var computerTurnsEnabled = true
    /// What the app icon's number counts (issue 3458), kept in the App
    /// Group for the notification extension.
    @State private var badgeMode = AppIconBadge.mode
    /// Plays a notification sound once when it's picked.
    @State private var soundPreview = HermesRingtonePreview()

    private func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var relayDraftIsUnsaved: Bool {
        trimmed(relayDraft) != trimmed(customRelayURL)
    }

    private func saveRelay(_ value: String) {
        // Return in the field reaches here too, so this mirrors the
        // disabled buttons: never start a second move mid-move.
        guard !notifications.isWorking else { return }
        let value = trimmed(value)
        guard PushNotificationService.isValidRelayInput(value) else {
            relayDraftInvalid = true
            Haptics.error()
            return
        }
        relayDraftInvalid = false
        relayDraft = value
        if value != customRelayURL {
            customRelayURL = value
            Haptics.light()
        }
        // Runs even when the value is unchanged, so a move that failed
        // earlier can be retried.
        Task { await notifications.applyRelayChange() }
    }

    var body: some View {
        SettingsDetailContainer(saysScope: true) {
            ConduitSettingsSection(title: AppLocalization.string("This iPhone", table: .settings), symbol: "bell.badge", tint: .conduitAura) {
                SettingsMetricRow(
                    label: AppLocalization.string("Status"),
                    value: notifications.statusText,
                    valueColor: notifications.isEnabled ? .green : .secondary,
                    statusDot: notifications.isEnabled ? .green : nil
                )
                Button {
                    Task {
                        let wasEnabled = notifications.isEnabled
                        if notifications.isEnabled {
                            await notifications.disable()
                        } else {
                            await notifications.enable()
                        }
                        if notifications.lastError == nil && notifications.isEnabled != wasEnabled {
                            Haptics.success()
                            // Just turned on: pair this dashboard's profile
                            // now rather than on the next connect.
                            if notifications.isEnabled { await appState.refreshNotifierPluginStatus() }
                        } else {
                            Haptics.error()
                        }
                    }
                } label: {
                    Label(
                        notifications.isWorking ? AppLocalization.string("Updating…") : (notifications.isEnabled ? AppLocalization.string("Turn off notifications", table: .settings) : AppLocalization.string("Enable notifications", table: .settings)),
                        systemImage: notifications.isEnabled ? "bell.slash" : "bell.badge.fill"
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6).frame(minHeight: 48)
                    .foregroundStyle(notifications.isEnabled ? Color.primary : Color.white)
                }
                .disabled(notifications.isWorking || notifications.isPairing)
                .conduitGlassControl(
                    cornerRadius: 17,
                    tint: notifications.isEnabled ? .red.opacity(0.18) : .conduitAccent,
                    prominent: !notifications.isEnabled
                )
                if let error = notifications.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .scaledFont(.footnote)
                        .foregroundStyle(.red)
                }
            }

            // #605: a running turn on the Lock Screen and in the Dynamic
            // Island. Updated by Conduit while it runs; in the background
            // only through the relay, so it needs notifications on. A Mac
            // has neither (issue 1877).
            if LiveTurnActivities.isAvailable {
                ConduitSettingsSection(title: AppLocalization.string("Lock Screen", table: .settings), symbol: "lock.iphone", tint: .conduitAccent) {
                    Toggle(isOn: Binding(
                        get: { liveActivitiesEnabled },
                        set: { value in
                            Haptics.selection()
                            liveActivitiesEnabled = value
                            if !value { LiveTurnActivities.shared?.endAll() }
                            LiveTurnActivities.shared?.syncStartToken()
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AppLocalization.string("Show progress on the Lock Screen", table: .settings))
                            Text(AppLocalization.string("While Hermes works on a message you sent: what it's doing, how long it has run, its tools and context. Keeps updating in the background when notifications are on.", table: .settings))
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(.conduitAccent)
                    .accessibilityIdentifier("notifications.live-activities")
                    // Issue 3605: a turn sent from Conduit for desktop, which
                    // the relay starts on this iPhone, so it needs
                    // notifications on.
                    Toggle(isOn: Binding(
                        get: { liveActivitiesEnabled && computerTurnsEnabled },
                        set: { value in
                            Haptics.selection()
                            computerTurnsEnabled = value
                            LiveTurnActivities.shared?.computerTurnsChanged()
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AppLocalization.string("Messages from your computer", table: .settings))
                            Text(AppLocalization.string("Also shows a message you sent from Conduit for desktop, and lights the screen once when it starts. Needs notifications on.", table: .settings))
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(.conduitAccent)
                    .disabled(!liveActivitiesEnabled)
                    .accessibilityIdentifier("notifications.live-activities.computer")
                    SettingsRowScopeLine("Messages from your computer", in: "Lock Screen")
                }
            }

            // The number on Conduit's icon (issue 3458). Counted by Conduit
            // too, so it shows with notifications off; with them on it moves
            // while Conduit isn't running.
            ConduitSettingsSection(title: AppLocalization.string("Badge", table: .settings), symbol: "app.badge", tint: .conduitAccent) {
                VStack(alignment: .leading, spacing: 4) {
                    ConduitMenuPicker(
                        value: badgeMode,
                        choices: AppIconBadge.Mode.allCases.map { (id: $0, title: $0.title) },
                        onSelect: { choice in
                            guard choice != badgeMode else { return }
                            Haptics.selection()
                            badgeMode = choice
                            AppIconBadge.mode = choice
                            appState.scheduleAppIconBadgeRefresh()
                        }
                    ) {
                        Text(AppLocalization.string("App icon badge", table: .settings))
                    }
                    .accessibilityIdentifier("notifications.badge")
                    Text(badgeMode.caption)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if notifications.isEnabled {
                ConduitSettingsSection(title: AppLocalization.string("Notify me when", table: .settings), symbol: "slider.horizontal.3", tint: .conduitAccent) {
                    // The relay keeps one set of preferences per iPhone.
                    if appState.savedDashboardRegistry.dashboards.count > 1 {
                        Text(AppLocalization.string("These apply to every dashboard paired with this iPhone.", table: .settings))
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    notificationToggle(AppLocalization.string("Approval needed"), detail: AppLocalization.string("A tool is waiting for approval", table: .settings), keyPath: \.approvalNeeded)
                    notificationToggle(AppLocalization.string("Input needed"), detail: AppLocalization.string("Hermes needs your answer", table: .settings), keyPath: \.inputNeeded)
                    notificationToggle(AppLocalization.string("Response ready"), detail: AppLocalization.string("An active turn finishes", table: .settings), keyPath: \.responseReady)
                    notificationToggle(AppLocalization.string("Turn failed"), detail: AppLocalization.string("A turn stops with an error", table: .settings), keyPath: \.turnFailed)
                    notificationToggle(AppLocalization.string("Background task finished"), detail: AppLocalization.string("A delegated agent completes", table: .settings), keyPath: \.backgroundTaskFinished)
                    // Linked Rooms: while the host's plugin keeps invites.
                    if appState.notifierPlugin.reports(RoomInvitesClient.capability) {
                        notificationToggle(AppLocalization.string("Room invites", table: .settings), detail: AppLocalization.string("Someone you've linked with invites you to a room", table: .settings), keyPath: \.roomInvite)
                    }
                    // Inbox feeds: while the host's plugin keeps feeds. Each
                    // feed's own push level still decides which notify.
                    if appState.offersFeeds {
                        notificationToggle(AppLocalization.string("Feed reports", table: .settings), detail: AppLocalization.string("A new report in an Inbox feed that notifies", table: .settings), keyPath: \.feedReport)
                    }
                    notificationToggle(AppLocalization.string("Approval & input sound", table: .settings), detail: AppLocalization.string("Play a sound when Hermes is waiting on you", table: .settings), keyPath: \.attentionSound)
                    notificationToggle(AppLocalization.string("Completion sound", table: .settings), detail: AppLocalization.string("Play a sound when a turn or task finishes", table: .settings), keyPath: \.completionSound)
                    notificationSoundPicker
                    notificationDetailPicker
                    notificationToggle(AppLocalization.string("Approval cards in pushes", table: .settings), detail: AppLocalization.string("Include approval details so cards work from notifications. Disable for maximum privacy.", table: .settings), keyPath: \.decisionCards)
                }

                // #115: which sources' replies notify, per profile on the host.
                if notifications.preferences.responseReady, appState.activeDashboardID != nil,
                   appState.notifierPlugin.reports(ReplySourcesClient.capability) {
                    ReplySourcesSettingsSection()
                }

                // Everything here is the ACTIVE dashboard's: its host's
                // notifier and its pairings. Other dashboards' pairings
                // share this iPhone's relay list but never stand in for it.
                ConduitSettingsSection(title: AppLocalization.string("Compatibility", table: .settings), symbol: "checkmark.seal", tint: .conduitAura) {
                    if appState.savedDashboardRegistry.dashboards.count > 1, let label = appState.savedDashboardRegistry.activeDashboardLabel {
                        Text("Showing \(label). Switch dashboards to check another one.")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    // The plugin itself has its own page; here only a way there
                    // when it needs attention.
                    if appState.notifierPlugin.needsAttention {
                        // Missing, or on the host but not running: nothing to update.
                        // A managed host's only offer is its restart: nothing to update.
                        pluginPageLink(appState.notifierPlugin.offersInstall || appState.notifierPlugin.isNotServed
                            || appState.notifierPlugin.isManaged
                            ? AppLocalization.string("Open Conduit plugin", table: .settings)
                            : AppLocalization.string("Update the Conduit plugin"))
                    }
                    if notifications.isFetchingMeta {
                        Text("Checking compatibility…")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        // The relay answers but no longer knows this iPhone: not
                        // "couldn't reach", which reads as an outage. It sits above
                        // the relay's rows and the pairings, which still show (issue 3502).
                        if notifications.relayForgotRegistration {
                            Text(verbatim: PushNotificationService.relayForgotRegistrationNotice)
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if let meta = notifications.relayMeta {
                            compatibilityRow(
                                title: AppLocalization.string("Push relay", table: .settings),
                                version: meta.version,
                                mark: meta.supportsDecisionCards ? .supported : .updateNeeded,
                                detail: meta.supportsDecisionCards
                                    ? AppLocalization.string("Supports decision cards", table: .settings)
                                    : AppLocalization.string("Decision cards need a relay update", table: .settings)
                            )
                            let pairings = NotificationDashboardPairings(
                                gateways: meta.gateways,
                                activeDashboardID: appState.activeDashboardID,
                                savedDashboardIDs: appState.savedDashboardRegistry.dashboards.map(\.id),
                                activeDashboardGatewayIDs: appState.activeDashboardRelayGatewayIDs
                            )
                            // Without a selected dashboard there is nothing to
                            // pair yet (and `pairings` is empty); the pairing
                            // section says to connect.
                            if pairings.thisDashboard.isEmpty, appState.activeDashboardID != nil {
                                compatibilityRow(
                                    title: AppLocalization.string("Not paired", table: .settings),
                                    version: nil,
                                    mark: .actionNeeded,
                                    detail: appState.notifierPlugin.reports("pairing")
                                        ? AppLocalization.string("Notifications from this dashboard don't reach this iPhone yet. Pair it below.", table: .settings)
                                        : AppLocalization.string("Notifications from this dashboard don't reach this iPhone yet. Create a pairing code below.", table: .settings)
                                )
                            }
                            ForEach(pairings.thisDashboard) { gateway in
                                gatewayRow(gateway)
                            }
                            if notifications.canRotateEncryptionKeys(gatewayIDs: pairings.thisDashboard.map(\.id)) {
                                Button {
                                    notifications.requestEncryptionKeyRotation()
                                    Task { await appState.provisionNotificationEncryptionNow() }
                                } label: {
                                    Label(AppLocalization.string("Rotate encryption keys", table: .settings), systemImage: "arrow.triangle.2.circlepath")
                                }
                                .scaledFont(.footnote)
                                // Keys being set up may be new ones already.
                                .disabled(notifications.isProvisioningEncryption)
                                Text("Conduit gives this dashboard's hosts new keys by itself every 7 days. The old keys still open notifications already on their way for 7 days.")
                                    .scaledFont(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            // One host, one set of commands, however many of its
                            // pairings are behind. The host row above already
                            // offers them when the plugin itself reports it is
                            // behind.
                            // Not on a host that manages the plugin: it isn't
                            // Conduit's to update there.
                            if !appState.notifierPlugin.needsAttention,
                               pairings.thisDashboard.contains(where: { Self.isOutdated($0) && !managesPairing($0) }) {
                                pluginPageLink(AppLocalization.string("Update the Conduit plugin"))
                            }
                            ForEach(pairings.unscoped) { gateway in
                                compatibilityRow(
                                    title: gateway.name,
                                    version: gateway.pluginVersion,
                                    mark: .actionNeeded,
                                    detail: AppLocalization.string("Paired before Conduit supported several dashboards, so its notifications can't be opened. Pair it again from the dashboard it belongs to.", table: .settings)
                                )
                            }
                            if pairings.otherDashboardsCount > 0 {
                                Text("\(pairings.otherDashboardsCount) more pairings belong to your other dashboards.")
                                    .scaledFont(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            if pairings.unrecognizedCount > 0 {
                                Text("\(pairings.unrecognizedCount) more pairings don't match any dashboard saved on this iPhone.")
                                    .scaledFont(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        } else if notifications.relayForgotRegistration {
                            // The notice above says it.
                            EmptyView()
                        } else if notifications.relayMetaFetchFailed {
                            Text("Couldn't reach the push relay to check compatibility.")
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Compatibility unknown. Your relay predates version reporting; decision cards may not be available until it updates.")
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .task {
                    // A launch before first unlock couldn't read the keys.
                    notifications.refreshEncryptionState()
                    await notifications.refreshMeta()
                }
                // Asked again on every visit and dashboard switch: the
                // connect-time check can miss (bridge still loading), and
                // the plugin may have been updated since.
                .task(id: appState.activeDashboardID) {
                    await appState.refreshNotifierPluginStatus()
                }

                ConduitSettingsSection(title: AppLocalization.string("Connect a Hermes profile", table: .settings), symbol: "link.badge.plus", tint: .conduitAura) {
                    if appState.notifierPlugin.reports("pairing") {
                        oneTapPairing
                    } else {
                        // Installed but not running: installing again can't
                        // help, nor on a managed host, whose copy is the host's.
                        if appState.notifierPlugin.isNotServed || appState.notifierPlugin.isManaged {
                            Text("Installed on this dashboard's host, but the dashboard doesn't run it. Turn it on in Hermes, then restart the gateway and the dashboard.")
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                            pluginPageLink(AppLocalization.string("Open Conduit plugin", table: .settings))
                        } else {
                            Text("Install the Conduit plugin on each dashboard's host, then create a short-lived pairing code here for each Hermes dashboard you want to reach.")
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                            pluginPageLink(AppLocalization.string("Install or update the Conduit plugin", table: .settings))
                        }
                        Button {
                            Task {
                                // Pairings are bound to the active dashboard
                                // (#148): pushes from the claimed gateway are
                                // stamped with its identity, so server A can
                                // never act against server B. The action is
                                // disabled without an active dashboard — Conduit
                                // never creates a new unscoped pairing.
                                guard let dashboardID = appState.activeDashboardID else { return }
                                await notifications.createPairingCode(dashboardID: dashboardID)
                                notifications.pairingCode == nil ? Haptics.error() : Haptics.success()
                            }
                        } label: {
                            Label(notifications.isWorking ? AppLocalization.string("Creating code…", table: .settings) : AppLocalization.string("Create pairing code", table: .settings), systemImage: "number")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6).frame(minHeight: 46)
                        }
                        .disabled(notifications.isWorking || notifications.isPairing || appState.activeDashboardID == nil)
                        .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.16))
                        if appState.activeDashboardID == nil {
                            Text("Connect to a dashboard before creating a pairing code.")
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                        }

                        if let code = notifications.pairingCode {
                            NotificationSetupCommand(step: 3, title: AppLocalization.string("Pair the active dashboard", table: .settings), command: "hermes conduit-push pair \(code)")
                            if let expiry = notifications.pairingExpiry {
                                Text("This code expires \(expiry).")
                                    .scaledFont(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                ConduitSettingsSection(title: AppLocalization.string("Verify pairing", table: .settings), symbol: "checkmark.seal", tint: .conduitAccent) {
                    Text("After pairing, run these on the same Hermes profile. First confirm the local relay credential, then send a test. You should receive the test notification on this iPhone within a few seconds.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                    NotificationSetupCommand(step: 4, title: AppLocalization.string("Check pairing status", table: .settings), command: "hermes conduit-push status")
                    NotificationSetupCommand(step: 5, title: AppLocalization.string("Send a test notification", table: .settings), command: "hermes conduit-push test")
                }
                ConduitSettingsSection(title: AppLocalization.string("How it works"), symbol: "hand.raised", tint: .conduitAura) {
                    Text("The notifier receives a revocable credential for this phone. Your gateway never needs the phone’s push token, and you can turn notifications off here at any time.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            // Always visible (#255): an unreachable custom relay makes
            // enabling fail, so the field must stay editable while
            // notifications are off — otherwise there is no way back.
            ConduitSettingsSection(title: AppLocalization.string("Push relay", table: .settings), symbol: "server.rack", tint: .conduitAura) {
                // Edits stay a draft until saved, so a half-typed URL never
                // becomes the relay; saving moves an active registration.
                TextField(PushNotificationService.defaultRelayURL.absoluteString, text: $relayDraft)
                    .textFieldStyle(.plain)
                    .scaledFont(.body.monospaced())
                    .padding(.vertical, 4)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .submitLabel(.done)
                    .accessibilityLabel(AppLocalization.string("Push relay URL", table: .settings))
                    .disabled(notifications.isWorking)
                    .onSubmit { saveRelay(relayDraft) }
                    .onChange(of: relayDraft) { _, _ in relayDraftInvalid = false }
                if relayDraftInvalid {
                    Label(AppLocalization.string("Enter a full HTTPS relay URL, like https://push.example.com.", table: .settings), systemImage: "exclamationmark.triangle.fill")
                        .scaledFont(.footnote)
                        .foregroundStyle(.red)
                }
                Text("Leave blank to use the default relay. A relay you run yourself only works with a Conduit build signed with your own Apple developer account, because Apple only delivers this app's notifications through its developer's key.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                if notifications.isEnabled && relayDraftIsUnsaved {
                    Text("Saving moves this iPhone to the new relay. You'll need to pair each Hermes profile again.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }
                // A failed move leaves the phone on the old relay with the
                // new one saved; the same button retries it.
                if relayDraftIsUnsaved || notifications.relayMovePending {
                    Button {
                        saveRelay(relayDraft)
                    } label: {
                        Label(
                            relayDraftIsUnsaved ? AppLocalization.string("Save relay", table: .settings) : AppLocalization.string("Retry relay move", table: .settings),
                            systemImage: relayDraftIsUnsaved ? "checkmark" : "arrow.clockwise"
                        )
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6).frame(minHeight: 44)
                    }
                    .disabled(notifications.isWorking)
                    .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.16))
                }
                // Raw, not trimmed: a whitespace-only value saved by an
                // older build can still be cleared.
                if !customRelayURL.isEmpty {
                    Button {
                        saveRelay("")
                    } label: {
                        Label(AppLocalization.string("Reset to default relay", table: .settings), systemImage: "arrow.counterclockwise")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6).frame(minHeight: 44)
                    }
                    .disabled(notifications.isWorking)
                    .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.16))
                }
                if let notice = notifications.relayNotice {
                    Label(notice, systemImage: "info.circle.fill")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Notifications")
        .task {
            await notifications.refresh()
            await notifications.refreshMeta()
        }
        .onDisappear { soundPreview.stop() }
    }

    /// A row that opens Settings > Conduit plugin.
    private func pluginPageLink(_ title: String) -> some View {
        NavigationLink(value: SettingsDestination.conduitPlugin) {
            HStack(spacing: 10) {
                Image(systemName: "puzzlepiece.extension")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .scaledFont(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("notifications.plugin-link")
    }

    /// Plugin 0.24+: this profile pairs with one tap, no code to type.
    /// Conduit also does it by itself on connect when nothing receives this
    /// profile's notifications yet.
    @ViewBuilder
    private var oneTapPairing: some View {
        let profile = appState.activeProfile
        // A plugin that keeps a pairing per device notifies them all (issue 2758).
        let everyDevice = appState.notifierPlugin.reports("pairing-devices")
        if everyDevice {
            Text(AppLocalization.string("Conduit pairs every profile on this dashboard with this device by itself, besides your other devices. Each one gets the notifications, and calls ring the one marked below.", table: .settings))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        } else {
            Text("Conduit pairs this dashboard's profile by itself. If it says another iPhone is paired, pairing here moves its notifications to this one.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        }
        Button {
            Task {
                pairing = true
                pairingError = nil
                pairTapProfile = profile
                do {
                    try await appState.pairProfileWithThisDevice(profile)
                    pairedDevicesRefresh += 1
                    Haptics.success()
                } catch {
                    pairingError = UserFacingError.message(for: error)
                    Haptics.error()
                }
                pairing = false
            }
        } label: {
            Label(
                // The automatic pairing runs on the same flag and holds the
                // button too, so it says so rather than looking stuck.
                pairing || notifications.isPairing ? AppLocalization.string("Pairing…", table: .settings) : AppLocalization.string("Pair \(profile) with this iPhone", table: .settings),
                systemImage: "link"
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6).frame(minHeight: 46)
        }
        .disabled(pairing || notifications.isPairing || notifications.isWorking || appState.activeDashboardID == nil
                  || !notifications.isEnabled)
        .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.16))
        .accessibilityIdentifier("notifications.pair")
        if !notifications.isEnabled {
            Text("Turn on notifications above to pair this profile.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        }
        if pairTapProfile != profile || pairing {
            EmptyView()
        } else if let pairingError {
            Label(pairingError, systemImage: "exclamationmark.triangle.fill")
                .scaledFont(.footnote)
                .foregroundStyle(.red)
        } else {
            Label(everyDevice
                  ? AppLocalization.string("Paired. Notifications from \(appState.profileDisplayName(profile)) now come to this device too.", table: .settings)
                  : AppLocalization.string("Paired. Notifications and calls from \(appState.profileDisplayName(profile)) now come to this iPhone.", table: .settings),
                  systemImage: "checkmark.circle.fill")
                .scaledFont(.footnote)
                .foregroundStyle(.green)
                .accessibilityIdentifier("notifications.paired")
        }
        if everyDevice {
            PairedDevicesList(profile: profile, refreshToken: pairedDevicesRefresh)
                // Another dashboard's or profile's list starts empty, not with this one's rows.
                .id("\(appState.activeDashboardID?.uuidString ?? "")|\(profile)")
        }
    }

    /// The update prompt requires evidence of oldness: either a
    /// reported-but-old version, or events that never carried one (pre-0.2).
    /// A gateway that has sent nothing is only "waiting".
    private static func isOutdated(_ gateway: RelayMetaInfo.Gateway) -> Bool {
        gateway.hasSentEventsButNeverReported
            || (gateway.pluginVersion != nil && !(gateway.supportsApprovalCards && gateway.supportsClarifyCards))
    }

    /// A pairing known to be this dashboard's, on a host that manages the
    /// plugin: nothing for Conduit to update there.
    private func managesPairing(_ gateway: RelayMetaInfo.Gateway) -> Bool {
        // By the relay id this dashboard recorded, not a `dashboard_id`
        // binding: an entry moved to another host keeps its id, and the old
        // host's pairing isn't the new host's to keep up to date.
        appState.notifierPlugin.isManaged && appState.activeDashboardRelayGatewayIDs.contains(gateway.id)
    }

    /// One relay pairing of the active dashboard: whether its notifier
    /// sends decision cards, from the plugin version its last push carried.
    @ViewBuilder
    private func gatewayRow(_ gateway: RelayMetaInfo.Gateway) -> some View {
        let isSupported = gateway.supportsApprovalCards && gateway.supportsClarifyCards
        let isOutdated = Self.isOutdated(gateway)
        // A host that manages the plugin updates it itself: say what's
        // missing without asking for an update. Only for a pairing known to
        // be this dashboard's (`managesPairing`): a legacy one may belong to
        // another host.
        let managed = isOutdated && managesPairing(gateway)
        compatibilityRow(
            title: gateway.name,
            version: gateway.pluginVersion,
            mark: isSupported ? .supported : (managed ? .notOnHost : isOutdated ? .updateNeeded : .unknown),
            detail: isSupported
                ? AppLocalization.string("Notifier supports approval and clarify cards", table: .settings)
                : managed
                ? AppLocalization.string("Approval and clarify cards need a newer plugin. This dashboard's host keeps the plugin up to date.", table: .settings)
                : gateway.hasSentEventsButNeverReported
                    ? AppLocalization.string("This profile's notifier predates decision cards — update it to receive them", table: .settings)
                    : gateway.pluginVersion == nil
                        ? AppLocalization.string("Waiting for the first notification from this profile", table: .settings)
                        : AppLocalization.string("Notifier update available — approval and clarify cards need a newer plugin", table: .settings)
        )
        // #431: whether this pairing's notifications are sealed so the relay
        // can't read them. Keys are set up automatically over the dashboard
        // connection once the host's notifier supports it.
        // The padlock is closed only when the host confirmed it seals with
        // the key this iPhone holds, and that key isn't long overdue.
        let assurance = notifications.encryptionAssurance(gatewayID: gateway.id)
        if notifications.unsavedRotationGatewayIDs.contains(gateway.id) {
            // A rotation the host took whose new key the Keychain refused:
            // said as it is, not as a generic mismatch.
            Label(AppLocalization.string("This host has a new encryption key that Conduit couldn't save on this iPhone, so its notifications show only generic text. Conduit asks for it again the next time it connects to this dashboard.", table: .settings), systemImage: "exclamationmark.triangle.fill")
                .scaledFont(.footnote)
                .foregroundStyle(.orange)
        } else if case .ensured(let createdAt, let rotates, let quantumSafe) = assurance {
            let date = createdAt.formatted(date: .abbreviated, time: .omitted)
            // The shield replaces the padlock once the key came from an
            // ML-KEM rotation: quantum-safe end to end.
            Label(
                quantumSafe
                    ? AppLocalization.string("End-to-end encrypted and quantum-safe, with a key from \(date). Only this iPhone can read these notifications; the relay sees when they arrive, not what they say. The key changes every 7 days.", table: .settings)
                    : !rotates
                        ? AppLocalization.string("End-to-end encrypted. Only this iPhone can read these notifications; the relay sees when they arrive, not what they say. Update this host's notifier so the key changes every 7 days.", table: .settings)
                        : NotificationKeyRotation.supportsPQ
                            ? AppLocalization.string("End-to-end encrypted with a key from \(date). Only this iPhone can read these notifications; the relay sees when they arrive, not what they say. The key changes every 7 days.", table: .settings)
                            : AppLocalization.string("End-to-end encrypted with a key from \(date). Only this iPhone can read these notifications; the relay sees when they arrive, not what they say. The key changes every 7 days; update to iOS 26 to make it quantum-safe.", table: .settings),
                systemImage: quantumSafe ? "lock.shield.fill" : "lock.fill"
            )
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
        } else if case .overdue = assurance {
            Label(AppLocalization.string("End-to-end encrypted, but the key is overdue for rotation. Open this host's dashboard in Conduit so it can hand over a new one.", table: .settings), systemImage: "lock.open")
                .scaledFont(.footnote)
                .foregroundStyle(.orange)
        } else if case .mismatched = assurance {
            Label(AppLocalization.string("This host's encryption key doesn't match this iPhone's, so its notifications show only generic text. Conduit sets up a new key the next time it connects to this dashboard.", table: .settings), systemImage: "lock.open")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        } else if case .unconfirmed = assurance {
            Label(AppLocalization.string("End-to-end encryption is set up on this iPhone. Conduit checks it with the host the next time it connects to this dashboard.", table: .settings), systemImage: "lock.open")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        } else if NotificationSharedSettings.keysProvisioned, notifications.encryptedGatewayIDs.isEmpty {
            // Keys were stored but none can be read (locked, or lost and
            // being set up again): every plaintext push shows generic text.
            Label(AppLocalization.string("Setting up encryption again, so notifications from this host show only generic text for now.", table: .settings), systemImage: "lock.open")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        } else if NotificationSharedSettings.keysProvisioned,
                  !NotificationSharedSettings.knownGatewayIDs.contains(gateway.id) {
            // Paired after encryption went on elsewhere: its plaintext can't
            // be told from a relay's forgery, so it only shows generic text.
            // These shared settings aren't observable; the row re-renders
            // because every change to them also changes encryptedGatewayIDs
            // or relayMeta.
            Label(AppLocalization.string("Not end-to-end encrypted, so notifications from this host show only generic text and don't open the chat. Update this host's notifier to turn encryption on.", table: .settings), systemImage: "lock.open")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        } else {
            Label(AppLocalization.string("Not end-to-end encrypted yet, so the relay can read these notifications. Conduit turns encryption on by itself once notifications are on and this host's notifier supports it.", table: .settings), systemImage: "lock.open")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private enum CompatibilityMark {
        case supported
        case updateNeeded
        /// Missing on a host that manages the plugin: nothing to do here.
        case notOnHost
        case actionNeeded
        case unknown
    }

    @ViewBuilder
    private func compatibilityRow(
        title: String,
        version: String?,
        mark: CompatibilityMark,
        detail: String
    ) -> some View {
        HStack(spacing: 10) {
            Group {
                switch mark {
                case .supported:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityLabel(AppLocalization.string("Supported"))
                case .updateNeeded:
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                        .accessibilityLabel(AppLocalization.string("Update needed"))
                case .notOnHost:
                    Image(systemName: "minus.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(AppLocalization.string("Not on this host"))
                case .actionNeeded:
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .accessibilityLabel(AppLocalization.string("Action needed", table: .settings))
                case .unknown:
                    Image(systemName: "questionmark.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(AppLocalization.string("Unknown"))
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).scaledFont(.subheadline.weight(.medium))
                    if let version {
                        Text("v\(version)")
                            .scaledFont(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                Text(detail)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    /// How much a notification says (#1415).
    /// Which sound Conduit's notifications play (NotificationSound), heard
    /// once on a pick.
    private var notificationSoundPicker: some View {
        let sound = notifications.preferences.sound
        return VStack(alignment: .leading, spacing: 4) {
            ConduitMenuPicker(
                value: sound,
                choices: NotificationSound.allCases.map { (id: $0, title: $0.title) },
                onSelect: { choice in
                    Haptics.selection()
                    soundPreview.play(choice.bundledURL, voiceInUse: appState.isVoiceInUse || appState.isCallHoldingAudio || appState.isWatchVoiceCallActive)
                    guard choice != sound else { return }
                    Task { await notifications.setSound(choice) }
                }
            ) {
                Text(AppLocalization.string("Notification sound", table: .settings))
            }
            .accessibilityIdentifier("notifications.sound")
            Text(AppLocalization.string("Conduit's notifications play it, so you can tell them from other apps' by ear. Calls from Hermes ring with their own ringtone.", table: .settings))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var notificationDetailPicker: some View {
        let detail = notifications.preferences.detail
        return VStack(alignment: .leading, spacing: 4) {
            ConduitMenuPicker(
                value: detail,
                choices: NotificationDetail.allCases.map { (id: $0, title: $0.title) },
                onSelect: { choice in
                    guard choice != detail else { return }
                    Haptics.selection()
                    Task { await notifications.setDetail(choice) }
                }
            ) {
                Text(AppLocalization.string("Show in notifications", table: .settings))
            }
            .accessibilityIdentifier("notifications.detail")
            Text(detail.caption)
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if detail != .generic {
                Text(verbatim: SystemSettings.worded(
                    iPhone: AppLocalization.string("To keep them off the Lock Screen, set Show Previews to When Unlocked in iOS Settings > Notifications > Conduit.", table: .settings),
                    iPad: AppLocalization.string("To keep them off the Lock Screen, set Show Previews to When Unlocked in iPad Settings > Notifications > Conduit.", table: .settings),
                    mac: AppLocalization.string("To keep them off the Lock Screen, set Show Previews to When Unlocked in System Settings → Notifications → Conduit.", table: .settings)
                ))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func notificationToggle(
        _ title: String,
        detail: String,
        keyPath: WritableKeyPath<ConduitNotificationPreferences, Bool>
    ) -> some View {
        Toggle(isOn: Binding(
            get: { notifications.preferences[keyPath: keyPath] },
            set: { value in
                Haptics.selection()
                Task { await notifications.setPreference(keyPath, enabled: value) }
            }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).scaledFont(.caption).foregroundStyle(.secondary)
            }
        }
        .tint(.conduitAccent)
    }
}

struct NotificationSetupCommand: View {
    let step: Int
    let title: String
    let command: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(step)")
                    .scaledFont(.caption.weight(.bold))
                    .conduitFixedGlyph()
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    // The sent-bubble fill: the dark-mode accent is too
                    // light under white text.
                    .background(Color.conduitUserBubble, in: Circle())
                Text(title).scaledFont(.subheadline.weight(.semibold))
            }
            Button {
                UIPasteboard.general.string = command
                Haptics.light()
                copied = true
            } label: {
                HStack(spacing: 10) {
                    Text(command)
                        .scaledFont(.caption.monospaced())
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .scaledFont(.caption.weight(.semibold))
                }
                .padding(12)
                // Copying is the card's whole purpose: the card is the tap
                // target, not just the command text inside it.
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .conduitGlassSurface(cornerRadius: 14, tint: .conduitAccent.opacity(0.08))
            .accessibilityLabel("Copy \(title) command")
        }
        .padding(.top, 4)
    }
}

private struct AboutSettingsDetail: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let profile: String
    @EnvironmentObject private var appState: AppState
    @State private var confirmingSavedChatsDelete = false
    @State private var savedChatsDeleted = false

    var body: some View {
        SettingsDetailContainer {
            ConduitSettingsSection(title: "Hermes Conduit", symbol: "info.circle", tint: .conduitAccent) {
                HStack(spacing: 12) {
                    ConduitAppIconArtwork(
                        assetName: appState.appIconChoice.previewAssetName,
                        size: 48
                    )
                    Text("A touch-first native client for your Hermes gateway.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }
                SettingsMetricRow(label: AppLocalization.string("Active profile", table: .settings), value: appState.profileDisplayName(profile))
                SettingsMetricRow(label: AppLocalization.string("Version"), value: ConduitAppVersion.display)
            }
            ConduitSettingsSection(title: AppLocalization.string("Data handling", table: .settings), symbol: "hand.raised", tint: .conduitAura) {
                Text("Conduit connects to the dashboard and gateway you configure. Conversations and attachments are handled by that Hermes installation.")
                    .scaledFont(.footnote).foregroundStyle(.secondary)
                Text("Conduit keeps your Chats lists, recent conversations and what each screen last showed on this device, so it opens straight to them while it connects. Each dashboard keeps its own until you sign out of it or remove it.")
                    .scaledFont(.footnote).foregroundStyle(.secondary)
                deleteSavedChatsButton
            }
            ConduitSettingsSection(title: AppLocalization.string("Links"), symbol: "link", tint: .conduitAccent) {
                Link(destination: URL(string: "https://kaishi00.github.io/hermes-conduit-notifier/privacy/")!) {
                    HStack {
                        Image(systemName: "lock.shield")
                        Text("Privacy policy")
                        Spacer()
                        Image(systemName: "arrow.up.right.square").scaledFont(.caption).foregroundStyle(.conduitTertiary)
                    }
                }
                Link(destination: URL(string: "https://kaishi00.github.io/hermes-conduit-notifier/support/")!) {
                    HStack {
                        Image(systemName: "lifepreserver")
                        Text("Support")
                        Spacer()
                        Image(systemName: "arrow.up.right.square").scaledFont(.caption).foregroundStyle(.conduitTertiary)
                    }
                }
                Link(destination: URL(string: "https://github.com/kaishi00/hermes-conduit-notifier")!) {
                    HStack {
                        Image(systemName: "chevron.left.forwardslash.chevron.right")
                        Text("GitHub")
                        Spacer()
                        Image(systemName: "arrow.up.right.square").scaledFont(.caption).foregroundStyle(.conduitTertiary)
                    }
                }
            }
            ConduitSettingsSection(title: AppLocalization.string("Disclaimer", table: .settings), symbol: "info.circle", tint: .conduitAura) {
                Text("Hermes Conduit is an independent client and is not affiliated with or endorsed by Nous Research. © 2026 Hermes Conduit.")
                    .scaledFont(.footnote).foregroundStyle(.secondary)
            }
        }.navigationTitle("Help & privacy")
    }

    private var deleteSavedChatsButton: some View {
        Button(role: .destructive) {
            confirmingSavedChatsDelete = true
        } label: {
            Label(
                savedChatsDeleted ? AppLocalization.string("Saved Chats Deleted", table: .settings) : AppLocalization.string("Delete Saved Chats"),
                systemImage: savedChatsDeleted ? "checkmark" : "trash"
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6).frame(minHeight: 48)
        }
        .disabled(savedChatsDeleted)
        .conduitGlassControl(cornerRadius: 17, tint: .red.opacity(0.18), prominent: false)
        .accessibilityIdentifier("settings.about.delete-saved-chats")
        .confirmationDialog("Delete the chats saved on this device?", isPresented: $confirmingSavedChatsDelete, titleVisibility: .visible) {
            Button("Delete Saved Chats", role: .destructive) {
                appState.deleteSavedChats()
                savedChatsDeleted = true
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the saved Chats lists, conversation copies, pictures, command notes and what each screen last showed, for every dashboard. Nothing changes on Hermes, and Conduit saves them again as you use it, except the command notes, which Hermes doesn't keep.")
        }
    }
}

/// A settings page: its sections on the backdrop, the title small in the
/// bar, and the list fading out under the bar (V2) rather than ending at a
/// line.
struct SettingsDetailContainer<Content: View>: View {
    var compact = false
    /// A page Settings home opens: it says who its settings are for. Not a
    /// sheet or a page under it, which take its environment.
    var saysScope = false
    @ViewBuilder let content: Content
    var body: some View {
        ZStack {
            SettingsBackdrop()
            ScrollView {
                VStack(alignment: .leading, spacing: compact ? 18 : 24) {
                    if saysScope { SettingsPageScopeLine() }
                    content
                }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .modifier(V2SoftTopScrollEdge(isOn: true))
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
    }
}

// MARK: - Shared settings components

struct ConduitSettingsSection<Content: View>: View {
    let title: String
    let symbol: String
    let tint: Color
    private let content: Content
    /// Settings search moves VoiceOver to the header when it lands here.
    @AccessibilityFocusState private var headerFocused: Bool

    init(
        title: String,
        symbol: String,
        tint: Color,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.content = content()
    }

    /// V2: the name over the card, as a Board lane's name sits over its
    /// cards, and a quiet card rather than a tinted glass slab.
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionHeader(title: title, symbol: symbol, tint: tint)
                .accessibilityFocused($headerFocused)
            SettingsCardScopeLine(title: title)
            VStack(alignment: .leading, spacing: 14) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .settingsCard()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Settings search finds a card by its title (SettingsSearchIndex).
        .settingsSearchAnchor(title) { headerFocused = true }
    }
}

/// A Settings card with no name over it, for a group whose first row
/// names it (Edit Bot's Advanced).
struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .settingsCard()
    }
}

/// A row in a Settings card that opens a page: its name, what it's set
/// to in grey, and a chevron, as Settings > Pulse's What Pulse remembers.
/// The caller's NavigationLink takes `.buttonStyle(.plain)`, so the row
/// reads like the rows beside it rather than in the accent.
struct SettingsLinkRow: View {
    let title: String
    var value: String?

    var body: some View {
        HStack {
            Text(verbatim: title)
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            if let value {
                Text(verbatim: value)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            SettingsChevron()
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

extension View {
    /// A caption inside a Settings card, under the control it explains.
    func settingsCaption() -> some View {
        scaledFont(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// A multi-line editor's field inside a Settings card, beside the
    /// rounded-border text fields.
    func settingsEditorBox() -> some View {
        scrollContentBackground(.hidden)
            .padding(6)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// Names a Settings card shows the same in every language.
enum SettingsNames {
    static let mcp = "MCP"
    static let json = "JSON"
}

/// A row in a Settings card that folds the rows after it: its name, an
/// optional grey line under it (what's on in there), and a chevron that
/// turns down while open. Not a DisclosureGroup: outside a List it indents
/// its rows without narrowing them, so their switches ran off the card (as
/// Settings > Phone found).
struct SettingsFoldRow: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { isOn.toggle() }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .scaledFont(.subheadline)
                        .foregroundStyle(.primary)
                    if let detail {
                        Text(verbatim: detail)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isOn ? 90 : 0))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(isOn ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed")))
    }
}

/// The chevron at the end of a Settings row that opens a page.
struct SettingsChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .scaledFont(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }
}

/// A settings page's still backdrop, its glow in `settingsGlowTint`: the
/// active profile's color in V2's Settings tab, as on its home page, so
/// pushing a page keeps it. An environment value rather than AppState, so a
/// sheet built on these pages needs nothing injected (check-sheet-environment).
struct SettingsBackdrop: View {
    @Environment(\.settingsGlowTint) private var glowTint

    var body: some View {
        ConduitBackdrop(glowTint: glowTint)
    }
}

/// A sheet's list you reorder or swipe, in Settings' look: the Settings
/// backdrop behind it and quiet card rows over it, rather than the system's
/// plain grey. Every other sheet is built from Settings' own pieces
/// (SettingsDetailContainer, ConduitSettingsSection, SettingsCard), as
/// the Settings tab is (Eric 2026-11-05); only a List keeps move and swipe.
struct ConduitList<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        List {
            content.listRowBackground(ConduitFormRowFill())
        }
        .conduitFormBackdrop()
    }
}

/// The fill of a `ConduitList` row: `settingsCard`'s faint fill, a little
/// stronger in dark mode, where 0.05 left rows hard to tell from the glow.
struct ConduitFormRowFill: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05)
    }
}

extension View {
    /// The Settings backdrop behind a grouped Form or List, for a list whose
    /// rows take `ConduitFormRowFill` themselves.
    func conduitFormBackdrop() -> some View {
        scrollContentBackground(.hidden)
            .background { SettingsBackdrop().ignoresSafeArea() }
            .tint(.conduitAccent)
    }
}

private struct SettingsGlowTintKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}

extension EnvironmentValues {
    /// The glow color of settings pages' backdrops; nil keeps the gold.
    var settingsGlowTint: Color? {
        get { self[SettingsGlowTintKey.self] }
        set { self[SettingsGlowTintKey.self] = newValue }
    }
}

/// A settings group's name over its card: a small symbol in the group's
/// color, then the name.
struct SettingsSectionHeader: View {
    let title: String
    let symbol: String
    let tint: Color

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .scaledFont(.caption.weight(.semibold))
                .conduitFixedGlyph()
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(title)
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// A settings group's card: a faint fill and hairline over the backdrop,
    /// like the V2 Scheduled list, so a page of them stays calm.
    func settingsCard(cornerRadius: CGFloat = 20) -> some View {
        background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
            }
    }
}

/// Settings' action buttons: a gold capsule that shrinks a little on V2's
/// overshoot spring while pressed. `.settings` is any action in a card
/// (Add the shortcut, Check again, Set up); `.settingsPrimary` is the one
/// that commits what was typed (Save, Add key, Apply).
struct SettingsButtonStyle: ButtonStyle {
    var isPrimary = false
    /// `.settings` in red, for an action that stops something (a
    /// workstream's Stop).
    var isDestructive = false

    func makeBody(configuration: Configuration) -> some View {
        SettingsButtonLabel(configuration: configuration, isPrimary: isPrimary, isDestructive: isDestructive)
    }
}

extension ButtonStyle where Self == SettingsButtonStyle {
    static var settings: SettingsButtonStyle { SettingsButtonStyle() }
    static var settingsPrimary: SettingsButtonStyle { SettingsButtonStyle(isPrimary: true) }
    static var settingsDestructive: SettingsButtonStyle { SettingsButtonStyle(isDestructive: true) }
}

private struct SettingsButtonLabel: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let configuration: ButtonStyleConfiguration
    let isPrimary: Bool
    var isDestructive = false

    private var tint: Color { isDestructive ? .red : .conduitAccent }

    /// Dark text on the bright dark-mode gold; white on the light-mode
    /// brown, where dark text read poorly.
    private var primaryText: Color {
        colorScheme == .dark ? Color.black.opacity(0.85) : .white
    }

    var body: some View {
        configuration.label
            .scaledFont(.subheadline.weight(.semibold))
            .foregroundStyle(isPrimary ? primaryText : tint)
            .padding(.horizontal, isPrimary ? 16 : 14)
            .frame(minHeight: isPrimary ? 38 : 36)
            .background(isPrimary ? tint : tint.opacity(isDestructive ? 0.12 : 0.15), in: Capsule())
            .overlay {
                if !isPrimary {
                    Capsule().strokeBorder(tint.opacity(0.4), lineWidth: 0.5)
                }
            }
            // A 44 pt touch target around the smaller capsule.
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.95 : 1)
            .opacity(configuration.isPressed && reduceMotion ? 0.7 : 1)
            .animation(ConduitMotion.overshoot(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

/// A settings list row's ⋯ menu (Edit, Delete) in place of a gold pencil
/// and a red minus on every row.
struct SettingsRowMenu: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// The row's name, so VoiceOver says which row the menu acts on.
    let itemName: String
    var onEdit: (() -> Void)?
    let onDelete: () -> Void

    var body: some View {
        Menu {
            if let onEdit {
                Button(action: onEdit) {
                    Label(AppLocalization.string("Edit"), systemImage: "pencil")
                }
            }
            Button(role: .destructive, action: onDelete) {
                Label(AppLocalization.string("Delete"), systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(AppLocalization.string("More")))
        .accessibilityValue(Text(verbatim: itemName))
    }
}

struct SettingsMetricRow: View {
    let label: String
    let value: String
    var valueColor: Color = .secondary
    var statusDot: Color?
    var lineLimit: Int? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // Large text: the value goes under its label instead of squeezing
        // into a sliver beside it.
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    statusIndicator
                    Text(value)
                        .scaledFont(.subheadline.weight(.medium))
                        .foregroundStyle(valueColor)
                        .lineLimit(lineLimit.map { $0 + 1 })
                        .truncationMode(.middle)
                }
            }
            .scaledFont(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(spacing: 10) {
                Text(label)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 16)
                statusIndicator
                Text(value)
                    .scaledFont(.subheadline.weight(.medium))
                    .foregroundStyle(valueColor)
                    .lineLimit(lineLimit)
                    .multilineTextAlignment(.trailing)
            }
            .scaledFont(.subheadline)
        }
    }

    @ViewBuilder
    private var statusIndicator: some View {
        if let statusDot {
            Circle()
                .fill(statusDot)
                .frame(width: 7, height: 7)
                .shadow(color: statusDot.opacity(0.7), radius: 4)
        }
    }
}
