//
//  ModelPickerView.swift
//  Conduit
//
//  Bottom sheet for model selection and reasoning effort control.
//

import SwiftUI
import UIKit

/// Whether a tapped row should ask Hermes to switch models. Re-sending the
/// current model (re-tapping the checked row) would re-trigger the gateway's
/// expensive-model confirmation for no reason.
func modelPickerSelectionChanged(
    selectedModel: String,
    selectedProvider: String,
    runtimeModel: String,
    runtimeProvider: String
) -> Bool {
    let model = selectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty, !ProviderInfo.normalized(selectedProvider).isEmpty else { return false }
    return model != runtimeModel.trimmingCharacters(in: .whitespacesAndNewlines)
        || ProviderInfo.normalized(selectedProvider) != ProviderInfo.normalized(runtimeProvider)
}

/// `model.options` lists a provider only when Hermes can detect its
/// credentials, so a chat can run on a provider that has no row (or only an
/// empty skeleton) and the model it runs on has no row to check (issue 3595).
/// A missing provider gets a one-model row and an empty one is seeded with it.
/// A populated row that lacks the model is left alone: Hermes filtered that id
/// deliberately. Bare `custom` is skipped because its endpoint is not part of
/// a picker row, so a same-named row cannot be told from another endpoint's.
func modelProvidersIncludingCurrentSelection(
    _ providers: [ProviderInfo],
    model: String,
    provider: String
) -> [ProviderInfo] {
    let provider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
    let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty, !provider.isEmpty, ProviderInfo.normalized(provider) != "custom" else { return providers }
    let current = ModelInfo(id: model, label: nil, reasoningCapable: false)
    guard let index = providers.firstIndex(where: { $0.matches(provider) }) else {
        return [ProviderInfo(name: provider, models: [current])] + providers
    }
    guard providers[index].models.isEmpty else { return providers }
    return providers.enumerated().map { offset, row in
        offset == index ? ProviderInfo(
            name: row.name,
            models: [current],
            displayName: row.displayName,
            aliases: row.aliases,
            isCurrent: row.isCurrent,
            speedCapabilities: row.speedCapabilities,
            reasoningCapabilities: row.reasoningCapabilities,
            quota: row.quota
        ) : row
    }
}

/// The reasoning levels offered in the Model sheet and on the composer chip,
/// lowest first. Hermes turns reasoning off with "none".
enum ReasoningEffortLevel: String, CaseIterable, Identifiable {
    case off = "none"
    case minimal, low, medium, high, xhigh, max, ultra

    var id: String { rawValue }

    /// The level for the runtime's effort word, where empty means off. Nil
    /// for a word Conduit doesn't offer.
    init?(runtimeEffort: String) {
        let word = runtimeEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.init(rawValue: word.isEmpty || word == "off" ? "none" : word)
    }

    /// What to show for a runtime effort word: the level's title, or the
    /// raw gateway word made readable when Conduit doesn't list it.
    static func displayTitle(for runtimeEffort: String) -> String {
        if let level = ReasoningEffortLevel(runtimeEffort: runtimeEffort) { return level.title }
        return runtimeEffort.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }

    var title: String {
        switch self {
        case .off: return AppLocalization.string("Off")
        case .minimal: return AppLocalization.string("Minimal", table: .settings)
        case .low: return AppLocalization.string("Low")
        case .medium: return AppLocalization.string("Medium")
        case .high: return AppLocalization.string("High")
        case .xhigh: return AppLocalization.string("Extra High")
        case .max: return AppLocalization.string("Max", table: .settings)
        case .ultra: return AppLocalization.string("Ultra", table: .settings)
        }
    }

    /// The level's name on the reasoning's row of steps, where the long
    /// names don't fit (desktop issue 1158, layout B).
    var shortTitle: String {
        switch self {
        case .minimal: return AppLocalization.string("Min", table: .settings)
        case .medium: return AppLocalization.string("Med", table: .settings)
        case .xhigh: return AppLocalization.string("XHigh", table: .settings)
        default: return title
        }
    }
}

/// The session's speed as Hermes' `/fast` words: normal, Fast (OpenAI
/// Priority / Anthropic Fast Mode) or OpenAI Ultrafast.
enum ModelSpeed: String, CaseIterable, Identifiable {
    case normal, fast, ultrafast

    var id: String { rawValue }

    /// The speed the runtime reports. Ultrafast needs `service_tier`; a
    /// gateway that only sends `fast` reads as Fast or normal.
    init(fast: Bool, serviceTier: String) {
        guard fast else { self = .normal; return }
        self = serviceTier.lowercased() == "ultrafast" ? .ultrafast : .fast
    }

    /// The tier word session info reports for this speed.
    var serviceTier: String {
        switch self {
        case .normal: return ""
        case .fast: return "priority"
        case .ultrafast: return "ultrafast"
        }
    }

    var title: String {
        switch self {
        case .normal: return AppLocalization.string("Off")
        case .fast: return AppLocalization.string("Fast")
        case .ultrafast: return AppLocalization.string("Ultrafast")
        }
    }
}

/// What tapping a model row got from Hermes.
enum ModelPickerSwitchResult: Equatable {
    /// The model Hermes resolved the pick to. A deferred switch (mid-turn)
    /// applies at the next turn start; Hermes' session.info reports the
    /// pending pick meanwhile.
    case switched(model: String, deferred: Bool)
    /// Nothing was switched; Hermes wants this message confirmed first.
    case needsConfirmation(String)
    case failed(String)
}

/// Sends one model switch. A guarded pick comes back as needing
/// confirmation, so cancelling it leaves the session on its model.
@MainActor
func runModelPickerSwitch(
    to model: String,
    confirmed: Bool,
    setModel: @MainActor (_ confirmed: Bool) async throws -> ModelSwitchOutcome
) async -> ModelPickerSwitchResult {
    do {
        let outcome = try await setModel(confirmed)
        guard outcome.confirmRequired else {
            return .switched(model: outcome.model, deferred: outcome.deferred)
        }
        // A gateway that still asks after a confirmed retry would loop the
        // alert forever; report it instead.
        if confirmed {
            return .failed(
                outcome.confirmMessage.isEmpty
                    ? AppLocalization.string("Hermes did not accept the model switch.", table: .settings)
                    : outcome.confirmMessage
            )
        }
        return .needsConfirmation(
            outcome.confirmMessage.isEmpty
                ? AppLocalization.string("Hermes asks you to confirm switching to \(model).", table: .settings)
                : outcome.confirmMessage
        )
    } catch {
        return .failed(UserFacingError.message(for: error))
    }
}

/// The speed to write after switching to a model: Ultrafast falls back to
/// Fast on a model that doesn't offer it (a row that says nothing counts as
/// lacking it). Nil leaves the speed alone.
func modelPickerSpeedAfterSwitch(_ speed: ModelSpeed, ultrafastOffered: Bool?) -> ModelSpeed? {
    speed == .ultrafast && ultrafastOffered != true ? .fast : nil
}

/// What this sheet last switched Hermes to: the catalog row picked and the
/// name Hermes resolved it to (an alias can resolve to another name).
struct ModelPickerSwitchedRow: Equatable {
    var selection: ModelPickerSelection
    var resolvedModel: String
}

/// Whether a tap sends a model switch for `selection`. A row this sheet
/// already switched to is skipped only while the runtime still runs what
/// Hermes resolved it to; any outside change re-syncs it.
func modelPickerShouldSwitch(
    _ selection: ModelPickerSelection,
    lastSwitched: ModelPickerSwitchedRow?,
    runtimeModel: String,
    runtimeProvider: String
) -> Bool {
    if let lastSwitched, lastSwitched.selection == selection,
       lastSwitched.resolvedModel == runtimeModel,
       ProviderInfo.normalized(selection.provider) == ProviderInfo.normalized(runtimeProvider) {
        return false
    }
    return modelPickerSelectionChanged(
        selectedModel: selection.model,
        selectedProvider: selection.provider,
        runtimeModel: runtimeModel,
        runtimeProvider: runtimeProvider
    )
}

/// What a model list shows before it has rows to pick from: the model
/// sheet and the Model page's editors tell a fetch that failed (with Try
/// Again) from a gateway that lists no models, and neither from loading.
enum ModelCatalogState: Equatable {
    case loading
    case failed
    case empty
    case ready

    /// `providers` is nil until a load succeeds. A re-load that fails keeps
    /// the rows it already had.
    static func of(providers: [ProviderInfo]?, failed: Bool) -> ModelCatalogState {
        if let providers, !providers.isEmpty { return .ready }
        if failed { return .failed }
        return providers == nil ? .loading : .empty
    }
}

/// Hermes answers a model picker from its cache of each provider's model
/// list and fetches a list that is stale or missing in the background, so
/// a first read can list only a provider's built-in models and miss the
/// ones only its live list has (issue 1807). Every model picker reads once
/// more after that fetch has had time to land, while it's still open.
enum ModelCatalogSettle {
    static let delay: Duration = .seconds(4)

    /// `read` again after the delay, unless the picker closed meanwhile.
    static func readAgain(_ read: () async -> Void) async {
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled else { return }
        await read()
    }
}

/// Refresh models, in a model picker's toolbar: asks Hermes for every
/// provider's live list, for a model it hasn't listed yet (issue 1807).
struct RefreshModelsButton: View {
    let refreshing: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if refreshing {
                ProgressView()
            } else {
                Image(systemName: "arrow.clockwise")
            }
        }
        .disabled(refreshing)
        .tint(.conduitAccent)
        .macTooltip(AppLocalization.string("Refresh models", table: .settings))
        .accessibilityLabel(AppLocalization.string("Refresh models", table: .settings))
    }
}

/// A model picker's catalog (the model sheet's, the bot editor's): the
/// models kept from Hermes' last answer until it answers again (#1533),
/// and whether a read failed.
struct KeptModelCatalog: Equatable {
    private(set) var providers: [ProviderInfo] = []
    /// There are rows to show, kept or Hermes'.
    private(set) var loaded = false
    /// Hermes answered since the picker opened. Only then can a row be
    /// picked: a list that didn't load is never picked from.
    private(set) var answered = false
    private(set) var failed = false
    /// The rows as Hermes or the kept answer gave them, without the chat's
    /// model folded in (issue 3595). A new endpoint's key is kept clear of
    /// these, so a folded row never stands in for Hermes' catalog. Nil until
    /// one is kept or Hermes answers.
    private(set) var listed: [ProviderInfo]?

    var state: ModelCatalogState { .of(providers: loaded ? providers : nil, failed: failed) }
    /// A read failed under the rows shown, kept or from an earlier answer
    /// (a Refresh models or the read again that failed): they stay up,
    /// saying so.
    var keptRowsFailed: Bool { failed && state == .ready }

    /// The models Hermes gave last, before the first frame. Nothing kept,
    /// or none, leaves the picker loading, unless the chat's model is folded
    /// in: then that row shows alone, with no catalog listed until Hermes
    /// answers (issue 3595).
    mutating func showKept(_ kept: [ProviderInfo], display: [ProviderInfo]? = nil) {
        guard !loaded, !(display ?? kept).isEmpty else { return }
        listed = kept.isEmpty ? nil : kept
        providers = display ?? kept
        loaded = true
    }

    // Replace the provisional folded row without claiming a catalog read
    // succeeded, unlocking picks or losing a failed-refresh notice.
    mutating func showRuntimeSelection(_ route: ModelPickerSelection) {
        providers = modelProvidersIncludingCurrentSelection(listed ?? [], model: route.model, provider: route.provider)
        loaded = listed != nil || !providers.isEmpty
    }

    mutating func readStarted() {
        failed = false
    }

    mutating func hermesAnswered(_ providers: [ProviderInfo], display: [ProviderInfo]? = nil) {
        listed = providers
        self.providers = display ?? providers
        loaded = true
        answered = true
    }

    /// A read that fails keeps the rows shown.
    mutating func readFailed() {
        failed = true
    }
}

struct ModelPickerSelection: Equatable {
    var model: String
    var provider: String
}

/// A tapped row Hermes wants confirmed before it switches.
private struct ModelPickerConfirmation: Equatable {
    var selection: ModelPickerSelection
    /// The row checked before the tap, still the session's model.
    var previous: ModelPickerSelection
    var message: String
}

struct ModelPickerView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var pickerOwner: ComposerDraftKey?
    @State private var selectedModel = ""
    @State private var selectedProvider = ""
    /// The runtime's effort word ("none" when off); set on tap.
    @State private var reasoningEffort = "none"
    @State private var isApplyingReasoning = false
    /// A level picked while another was being sent: it's sent next.
    @State private var queuedReasoning: ReasoningEffortLevel?
    /// All providers is pushed.
    @State private var showingProviders = false
    /// All providers opened the provider holding the pick; a collapse sticks.
    @State private var heldProviderOpened = false
    @State private var reasoningError: String?
    /// The speed or YOLO value being written, shown until Hermes answers.
    @State private var writingSpeed: ModelSpeed?
    @State private var writingYolo: Bool?
    /// The approval mode being written, shown until Hermes answers.
    @State private var writingApprovalMode: ApprovalMode?
    @State private var runSettingsError: String?
    /// The models, kept from Hermes' last answer until it answers: an
    /// empty list alone can't tell loading, failed and none apart.
    @State private var catalog = KeptModelCatalog()
    @State private var expandedProvider: String?
    @State private var editingVisibility = false
    @State private var visibility = ModelVisibility()
    /// The row being switched to, while Hermes answers.
    @State private var switchingRow: ModelPickerSelection?
    @State private var modelError: String?
    /// Says a switch made mid-turn waits for the reply to finish.
    @State private var modelNote: String?
    /// A pick Hermes will not switch to unconfirmed, with its guard message.
    @State private var pendingConfirmation: ModelPickerConfirmation?
    /// The catalog row this sheet last switched Hermes to, so a retry does
    /// not switch to it again while the row id and `runtime.model` differ.
    @State private var switchedRow: ModelPickerSwitchedRow?
    /// The model search: its text, the row the arrow keys have reached, and
    /// whether the field has focus.
    @State private var searchQuery = ""
    @State private var highlightedMatch = 0
    @FocusState private var searchFocused: Bool
    /// On a Mac or with a hardware keyboard: the field takes focus on open,
    /// a match is highlighted and Return picks it. On touch, Return only
    /// puts the keyboard away.
    @State private var keyboardDriven = false
    /// Whether the search field has had focus since the sheet opened, so
    /// the focus retry never pulls it back from a user who moved on.
    @State private var searchWasFocused = false
    /// The Add a provider sheet is up; the models are read again when it closes.
    @State private var addingProvider = false
    /// Refresh models is asking Hermes for every provider's live list.
    @State private var refreshingModels = false
    /// Counts the catalog reads, so only the last one asked lands.
    @State private var catalogRead = 0
    /// A plain read was asked while Refresh models ran (a provider added
    /// meanwhile): it runs once the refresh lands.
    @State private var readAfterRefresh = false
    /// The read that failed was Refresh models, so Try Again asks for the
    /// live lists again rather than the cached ones.
    @State private var refreshFailed = false

    var body: some View {
        NavigationStack {
            ZStack {
                // V2: a settings page's layout, each group's name over a
                // quiet card on the open chat's glow (a Bot Chat's bot's).
                ConduitBackdrop(glowTint: appState.profileGlowTint(appState.conversationIdentityProfile))

                ScrollViewReader { scroller in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            if editingVisibility {
                                ModelVisibilityEditor(
                                    visibility: $visibility,
                                    providers: catalog.providers,
                                    expandedProvider: selectedProvider
                                )
                            } else {
                                // The model in use and its reasoning lead,
                                // since reasoning changes most often.
                                currentModelSection
                                searchField
                                if searching {
                                    searchResultsSection
                                    addProviderRow
                                } else {
                                    // Pinned and recent models, then every
                                    // provider on a page of its own, so a
                                    // long catalog stays out of the way.
                                    quickPicksSection
                                    allProvidersRow
                                }
                                runSettingsSection
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 24)
                    }
                    .scrollIndicators(.hidden)
                    .scrollDismissesKeyboard(.interactively)
                    .modifier(V2SoftTopScrollEdge(isOn: true))
                    .onChange(of: highlightedMatch) { _, index in
                        let matches = searchMatches
                        guard searching, matches.indices.contains(index) else { return }
                        withAnimation(ConduitMotion.response) {
                            scroller.scrollTo(matches[index].id)
                        }
                    }
                }
            }
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $showingProviders) {
                allProvidersPage
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    refreshModelsButton
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(editingVisibility ? AppLocalization.string("Done") : AppLocalization.string("Edit")) {
                        if editingVisibility {
                            appState.saveChatModelVisibility(visibility)
                            editingVisibility = false
                        } else {
                            startEditingVisibility()
                        }
                    }
                    .scaledFont(.subheadline.weight(.semibold))
                    .tint(.conduitAccent)
                }
            }
        }
        .preferredColorScheme(appState.themePreference.colorScheme)
        .sheet(isPresented: $addingProvider, onDismiss: { Task { await loadModels() } }) {
            if let bridge = appState.dashboardTicketBridge {
                AddProviderSheetHost(
                    bridge: bridge,
                    profile: appState.conversationIdentityProfile,
                    profileName: appState.profileDisplayName(appState.conversationIdentityProfile),
                    answers: appState.screenAnswers(profile: appState.conversationIdentityProfile),
                    catalog: catalog.listed,
                    loadCatalog: {
                        await loadModels()
                        return catalog.listed
                    },
                    profiles: { appState.profiles }
                )
                .environmentObject(appState)
            }
        }
        .onAppear {
            // Seeded here, not after the catalog loads, so a failed catalog
            // fetch still shows the real level.
            reasoningEffort = appState.chatRuntimeState.reasoningEffort.isEmpty ? "none" : appState.chatRuntimeState.reasoningEffort
            // Seeded here, not after the catalog loads: a failed fetch would
            // leave it empty for Done to save, and a late one would replace
            // edits already made.
            visibility = appState.chatModelVisibility
            // The models Hermes gave last, kept on the phone, with the
            // chat's model checked, before the first frame; Hermes' answer
            // follows (#1533). Hermes' kept answer leaves out a provider it
            // can't detect the credentials of, so the chat's model is folded
            // in here too (issue 3595).
            pickerOwner = appState.composerDraftKeyOnScreen
            let initial = appState.composerModelChoice
            let kept = appState.keptChatModelProviders()
            catalog.showKept(kept, display: modelProvidersIncludingCurrentSelection(
                kept,
                model: initial?.model ?? appState.chatRuntimeState.model,
                provider: initial?.provider ?? appState.chatRuntimeState.provider
            ))
            if switchingRow == nil {
                selectedModel = initial?.model ?? appState.chatRuntimeState.model
                selectedProvider = initial?.provider ?? appState.chatRuntimeState.provider
            }
        }
        .task {
            await loadModels()
            // Hermes fetches a stale provider list in the background
            // meanwhile; a Refresh models under way asks for it anyway.
            await ModelCatalogSettle.readAgain { await loadModels() }
        }
        .task {
            // On a Mac or with a hardware keyboard, typing a model's name
            // comes first. Asked again once the sheet settles, since a focus
            // request made while it slides in can be dropped.
            keyboardDriven = modelSearchFocusesOnOpen()
            guard keyboardDriven else { return }
            searchFocused = true
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, !searchWasFocused, !editingVisibility else { return }
            searchFocused = true
        }
        .onChange(of: appState.composerDraftKeyOnScreen) { _, owner in
            guard pickerStillOwnsChat else { dismiss(); return }
            pickerOwner = owner
        }
        .onChange(of: runtimeSelection) { previous, route in
            // session.info may arrive while the picker is already open.
            guard previous.model.isEmpty || previous.provider.isEmpty,
                  pickerStillOwnsChat, switchingRow == nil, switchedRow == nil,
                  appState.showsJustCreatedChat, !route.model.isEmpty else { return }
            let matches = searchMatches
            let held = matches.indices.contains(highlightedMatch) ? matches[highlightedMatch].id : nil
            catalog.showRuntimeSelection(route)
            selectedModel = route.model
            selectedProvider = route.provider
            if let held { highlightedMatch = searchMatches.firstIndex { $0.id == held } ?? 0 }
        }
        .onChange(of: searchQuery) { _, _ in highlightedMatch = 0 }
        // Edit can hide the highlighted match.
        .onChange(of: editingVisibility) { _, _ in highlightedMatch = 0 }
        .onChange(of: searchFocused) { _, focused in
            if focused { searchWasFocused = true }
        }
        // Esc closes the sheet, as the picker's taps already applied.
        .background {
            Button(AppLocalization.string("Close")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .onChange(of: appState.chatRuntimeState.reasoningEffort) { _, effort in
            // Follow a level changed elsewhere (another device, a chat
            // switch), but not mid-tap, so the tapped pill doesn't flicker.
            guard !isApplyingReasoning else { return }
            reasoningEffort = effort.isEmpty ? "none" : effort
        }
        .onChange(of: modelError) { _, message in announce(message) }
        .onChange(of: runSettingsError) { _, message in announce(message) }
        .onChange(of: modelNote) { _, message in announce(message) }
        .alert(
            "Switch model?",
            isPresented: Binding(
                get: { pendingConfirmation != nil },
                set: { if !$0 { pendingConfirmation = nil } }
            ),
            presenting: pendingConfirmation
        ) { confirmation in
            Button("Switch") {
                Task { @MainActor in
                    await switchModel(to: confirmation.selection, from: confirmation.previous, confirmed: true)
                }
            }
            // The row was never switched, so the checkmark stays where it is.
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text(confirmation.message)
        }
    }

    /// Matches replace the provider list once the catalog is in; until then
    /// the list's loading or failed state shows as usual.
    private var searching: Bool {
        !ModelSearchQuery(searchQuery).isEmpty
            && catalog.state == .ready
    }

    private var searchMatches: [ModelSearchMatch] {
        modelSearchMatches(in: visibleProviders, query: searchQuery)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(AppLocalization.string("Search providers or models"), text: $searchQuery)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($searchFocused)
                .onSubmit { pickHighlightedMatch() }
                .onKeyPress(.downArrow) { moveHighlight(1) }
                .onKeyPress(.upArrow) { moveHighlight(-1) }
                .onKeyPress(.escape) {
                    dismiss()
                    return .handled
                }
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Clear"))
            }
        }
        .scaledFont(.subheadline)
        .padding(11)
        .background(rowFoundation, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func moveHighlight(_ step: Int) -> KeyPress.Result {
        guard keyboardDriven, searching else { return .ignored }
        let matches = searchMatches
        highlightedMatch = modelSearchHighlight(highlightedMatch, moving: step, count: matches.count)
        // The highlight is only drawn, so VoiceOver hears which match
        // Return will pick.
        if matches.indices.contains(highlightedMatch) {
            let match = matches[highlightedMatch]
            // As the row reads: its name, its provider, then the id under a label.
            let spoken = [match.model.label ?? match.model.id, match.provider.title, match.model.label == nil ? nil : match.model.id]
                .compactMap { $0 }
                .joined(separator: ", ")
            AccessibilityNotification.Announcement(spoken).post()
        }
        return .handled
    }

    /// Return picks the highlighted match, as a tap would, and keeps the
    /// field focused for the next search. On touch it puts the keyboard away.
    private func pickHighlightedMatch() {
        guard keyboardDriven else {
            searchFocused = false
            return
        }
        searchFocused = true
        let matches = searchMatches
        guard matches.indices.contains(highlightedMatch), !modelRowsLocked else { return }
        pick(matches[highlightedMatch].model, provider: matches[highlightedMatch].provider)
    }

    /// Each match names its provider: several providers often serve the
    /// same model, and the pick switches to that provider's route.
    private var searchResultsSection: some View {
        ModelPickerSection(title: AppLocalization.string("Model"), symbol: "cpu", tint: .conduitAccent, flush: true) {
            let matches = searchMatches
            if matches.isEmpty {
                Text(verbatim: AppLocalization.string("Nothing matches “\(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines))”."))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            ForEach(Array(matches.enumerated()), id: \.element.id) { index, match in
                modelRow(match.model, provider: match.provider, showsProvider: true, isHighlighted: keyboardDriven && index == highlightedMatch)
                    .id(match.id)
                if index < matches.count - 1 {
                    Divider()
                        .overlay(rowStroke)
                        .padding(.leading, 16)
                }
            }
            // A model the catalog doesn't list (issue 2841), on any provider.
            if catalog.answered, let id = modelSearchTypedID(searchQuery) {
                // Checked against every listed row and what Edit hid, so a
                // hidden model stays hidden even once its row is gone, and
                // providers hidden with Edit stay out.
                let providers = modelSearchTypedIDProviders(catalog.providers, id: id, preferred: selectedProvider)
                    .filter { !visibility.isHidden(model: id, provider: $0) }
                if !providers.isEmpty {
                    if !matches.isEmpty {
                        Divider()
                            .overlay(rowStroke)
                            .padding(.leading, 16)
                    }
                    ModelTypedIDMenu(id: id, providers: providers) { provider, model in
                        pick(model, provider: provider)
                    }
                    .padding(.horizontal, 12)
                    .disabled(modelRowsLocked)
                }
            }
            if catalog.keptRowsFailed {
                catalogFailedRow
            }
        }
    }

    private var modelSection: some View {
        ModelPickerSection(title: AppLocalization.string("Providers", table: .settings), symbol: "server.rack", tint: .conduitAccent, flush: true) {
            switch catalog.state {
            case .loading, .failed, .empty:
                catalogStateRows
            case .ready:
                let shown = visibleProviders
                ForEach(shown, id: \.name) { provider in
                    providerCard(provider)
                    if provider.name != shown.last?.name {
                        Divider().overlay(rowStroke).padding(.leading, 46)
                    }
                }
                if shown.isEmpty {
                    Text("All providers are hidden. Tap Edit to restore one.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(16)
                }
                if catalog.keptRowsFailed {
                    // The kept models stay up; Hermes didn't answer.
                    catalogFailedRow
                }
            }

            modelStatusRows
        }
    }

    /// What a list shows before it has rows: loading, a failed read with
    /// Try Again, or a gateway with no models.
    @ViewBuilder
    private var catalogStateRows: some View {
        switch catalog.state {
        case .loading:
            ProgressView("Loading models…")
                .frame(maxWidth: .infinity)
                .padding(16)
        case .failed:
            catalogFailedRow
        case .empty:
            Text("No models are available from this gateway.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .padding(16)
        case .ready:
            EmptyView()
        }
    }

    /// The model the chat runs (the checked row) and its reasoning. A
    /// failed switch says why here, whichever list the tap came from.
    private var currentModelSection: some View {
        let provider = catalog.providers.row(named: selectedProvider)
        let model = selectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = provider?.models.first { $0.id == model }.map { provider?.title(for: $0, hiding: visibility) ?? model } ?? model
        return ModelPickerSection(title: AppLocalization.string("Model"), symbol: "cpu", tint: .conduitAccent, flush: true) {
            HStack(spacing: 12) {
                // The provider's logo, as on All providers; a cube for a model on no listed provider.
                Group {
                    if let provider {
                        ProviderLogoView(provider: provider, size: 22)
                    } else {
                        Image(systemName: "cube.transparent")
                            .scaledFont(.body.weight(.semibold))
                            .foregroundStyle(.conduitAccent)
                    }
                }
                .frame(width: 36, height: 36)
                .background(Color.conduitAccent.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: model.isEmpty ? AppLocalization.string("Default") : title)
                        .scaledFont(.headline)
                        .lineLimit(2)
                    if !selectedProvider.isEmpty {
                        Text(verbatim: provider?.title ?? selectedProvider)
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if switchingRow != nil {
                    ProgressView()
                        .accessibilityLabel(AppLocalization.string("Switching model", table: .settings))
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)

            modelStatusRows
                .padding(.top, -8)

            Divider().overlay(rowStroke).padding(.leading, 16)

            ReasoningEffortSteps(
                effort: reasoningEffort,
                // One write at a time: a model switch may change the
                // level under it.
                disabled: switchingRow != nil || (appState.isWritingReasoningEffort && !isApplyingReasoning),
                levels: offeredReasoningLevels,
                onCommit: { level in Task { @MainActor in await applyReasoning(level) } }
            )
            .padding(16)

            if let reasoningError {
                Label(reasoningError, systemImage: "exclamationmark.triangle.fill")
                    .scaledFont(.footnote)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .bottom], 16)
            }
        }
    }

    /// Pinned models, then the ones switched between lately, each naming
    /// its provider. Hidden until there's one to show.
    @ViewBuilder
    private var quickPicksSection: some View {
        let providers = visibleProviders
        let current = ModelPickerSelection(model: selectedModel, provider: selectedProvider)
        // Read once: a far chat's are decoded from what's kept.
        let picks = appState.chatModelQuickPicks
        let pinned = picks.pinnedRows(in: providers)
        let recent = picks.recentRows(in: providers, excluding: current)
        if catalog.state != .ready {
            ModelPickerSection(title: AppLocalization.string("Providers", table: .settings), symbol: "server.rack", tint: .conduitAccent, flush: true) {
                catalogStateRows
            }
        } else if !pinned.isEmpty || !recent.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ModelQuickPickGrid(title: AppLocalization.string("Pinned and recent", table: .settings)) {
                    ForEach(pinned + recent) { row in
                        quickPickTile(row, picks: picks)
                    }
                }
                if catalog.keptRowsFailed {
                    catalogFailedRow
                        .settingsCard()
                }
            }
        } else if catalog.keptRowsFailed {
            // No Pinned and recent tiles to sit under, but a failed read still says so
            // on the sheet, with Try Again.
            ModelPickerSection(title: AppLocalization.string("Providers", table: .settings), symbol: "server.rack", tint: .conduitAccent, flush: true) {
                catalogFailedRow
            }
        }
    }

    private func quickPickTile(_ row: ModelSearchMatch, picks: ModelQuickPicks) -> some View {
        let model = row.model, provider = row.provider
        return ModelQuickPickTile(
            title: provider.title(for: model),
            provider: provider,
            isSelected: selectedModel == model.id && provider.matches(selectedProvider),
            isSwitching: switchingRow.map { $0.model == model.id && provider.matches($0.provider) } ?? false,
            isPinned: picks.isPinned(model: model.id, provider: provider),
            pickDisabled: modelRowsLocked,
            onPick: { pick(model, provider: provider) },
            onTogglePin: { togglePin(model, provider: provider) }
        )
    }

    private func togglePin(_ model: ModelInfo, provider: ProviderInfo) {
        Haptics.selection()
        withAnimation(ConduitMotion.response) {
            appState.updateChatModelQuickPicks { $0.togglePin(model: model.id, provider: provider) }
        }
    }

    private func startEditingVisibility() {
        searchFocused = false
        editingVisibility = true
    }

    /// Every provider, on a page of its own.
    private var allProvidersRow: some View {
        Button {
            searchFocused = false
            heldProviderOpened = false
            showingProviders = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "server.rack")
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(.conduitAccent)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                Text(AppLocalization.string("All providers", table: .settings))
                    .scaledFont(.subheadline.weight(.semibold))
                Spacer(minLength: 12)
                if catalog.state == .ready {
                    Text(verbatim: "\(visibleProviders.count)")
                        .scaledFont(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 50)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .settingsCard()
        .accessibilityIdentifier("modelPicker.allProviders")
    }

    /// The providers, each opening to its models; the one holding the
    /// checked row opens first.
    private var allProvidersPage: some View {
        ZStack {
            ConduitBackdrop(glowTint: appState.profileGlowTint(appState.conversationIdentityProfile))
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    modelSection
                    addProviderRow
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
            .modifier(V2SoftTopScrollEdge(isOn: true))
        }
        .navigationTitle(AppLocalization.string("All providers", table: .settings))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            // A model missing from the list may need Hermes' live lists.
            ToolbarItem(placement: .topBarTrailing) {
                refreshModelsButton
            }
            // Hiding providers is the sheet's Edit; this page's goes back
            // to it, so "Tap Edit to restore one" holds here too.
            ToolbarItem(placement: .topBarTrailing) {
                Button(AppLocalization.string("Edit")) {
                    showingProviders = false
                    startEditingVisibility()
                }
                .scaledFont(.subheadline.weight(.semibold))
                .tint(.conduitAccent)
            }
        }
        // Opens the provider holding the pick, once: also when the list
        // arrives after the page did.
        .onAppear(perform: openHeldProvider)
        .onChange(of: visibleProviders.map(\.name)) { _, _ in
            if !heldProviderOpened { openHeldProvider() }
        }
    }

    private func openHeldProvider() {
        guard !heldProviderOpened,
              let held = visibleProviders.first(where: { $0.matches(selectedProvider) }) else { return }
        heldProviderOpened = true
        expandedProvider = held.name
    }

    /// A model missing from the list may need its provider connected first.
    @ViewBuilder
    private var addProviderRow: some View {
        // A provider is added on the dashboard on screen, so a chat opened in
        // place from another combined dashboard doesn't offer it here.
        if appState.dashboardTicketBridge != nil, appState.farChat == nil {
            Button {
                searchFocused = false
                addingProvider = true
            } label: {
                Label(AppLocalization.string("Add a provider", table: .settings), systemImage: "plus")
                    .scaledFont(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(.horizontal, 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.conduitAccent)
            .background(rowFoundation, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityIdentifier("modelPicker.addProvider")
        }
    }

    /// A read that fails keeps the models shown, saying so with Try Again.
    private var refreshModelsButton: some View {
        RefreshModelsButton(refreshing: refreshingModels) {
            Task { await refreshModels() }
        }
        .accessibilityIdentifier("modelPicker.refreshModels")
    }

    /// Refresh models, from the toolbar or Try Again after one failed.
    private func refreshModels() async {
        guard !refreshingModels else { return }
        refreshingModels = true
        await loadModels(refresh: true)
        refreshingModels = false
        // A provider added meanwhile isn't in the refresh's answer. A
        // refresh that failed stays said: Try Again asks again.
        let readSkipped = readAfterRefresh
        readAfterRefresh = false
        if readSkipped, !catalog.failed {
            await loadModels()
        }
    }

    private var catalogFailedRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(AppLocalization.string("Could not load models.", table: .settings))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Button(AppLocalization.string("Try Again")) {
                Task { if refreshFailed { await refreshModels() } else { await loadModels() } }
            }
                .scaledFont(.subheadline.weight(.semibold))
                .tint(.conduitAccent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    /// The composer's error banner sits behind this sheet, so a failed
    /// switch is reported here.
    @ViewBuilder
    private var modelStatusRows: some View {
        if let modelError {
            Label(modelError, systemImage: "exclamationmark.triangle.fill")
                .scaledFont(.footnote)
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        } else if let modelNote {
            Text(modelNote)
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
    }

    private func providerCard(_ provider: ProviderInfo) -> some View {
        let isExpanded = expandedProvider == provider.name

        return VStack(spacing: 0) {
            Button {
                withAnimation(ConduitMotion.response) {
                    expandedProvider = isExpanded ? nil : provider.name
                }
            } label: {
                HStack(spacing: 10) {
                    ProviderLogoView(provider: provider)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: provider.title)
                            .scaledFont(.subheadline.weight(.semibold))
                        if let summary = provider.quota?.summary {
                            ProviderQuotaLine(summary: summary)
                        }
                    }
                    Spacer(minLength: 12)
                    Text("\(provider.models.count)")
                        .scaledFont(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? Text("Expanded") : Text("Collapsed"))
            .frame(maxWidth: .infinity, alignment: .leading)

            if isExpanded {
                Divider()
                    .overlay(rowStroke)
                    .padding(.leading, 46)

                ForEach(provider.models, id: \.id) { model in
                    modelRow(model, provider: provider)
                    if model.id != provider.models.last?.id {
                        Divider()
                            .overlay(rowStroke)
                            .padding(.leading, 46)
                    }
                }
            }
        }
    }

    /// `showsProvider` for a search match, which isn't under its provider's
    /// name; `isHighlighted` for the match the arrow keys have reached.
    private func modelRow(
        _ model: ModelInfo,
        provider: ProviderInfo,
        showsProvider: Bool = false,
        isHighlighted: Bool = false
    ) -> some View {
        // The provider too, by any of its spellings: two providers can list
        // the same model id.
        let isSelected = selectedModel == model.id && provider.matches(selectedProvider)
        let isSwitching = switchingRow.map { $0.model == model.id && provider.matches($0.provider) } ?? false
        return Button {
            pick(model, provider: provider)
        } label: {
            HStack(spacing: 10) {
                if showsProvider {
                    ModelSearchResultText(title: model.label ?? model.id, detail: model.label == nil ? nil : model.id, provider: provider.title, logo: provider)
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.label ?? model.id)
                            .scaledFont(.subheadline.weight(.medium))
                            .lineLimit(1)
                        if model.label != nil {
                            Text(model.id)
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
                Spacer(minLength: 12)
                if isSwitching {
                    ProgressView()
                        .accessibilityLabel(AppLocalization.string("Switching model", table: .settings))
                } else if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.conduitAccent)
                        .accessibilityHidden(true)
                }
            }
            // Under the provider's name, unless the row names it.
            .padding(.leading, showsProvider ? 12 : 42)
            .padding(.trailing, 12)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? Color.conduitAccent.opacity(colorScheme == .dark ? 0.14 : 0.08) : .clear,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                if isHighlighted {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.conduitAccent, lineWidth: 2)
                }
            }
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(modelRowsLocked)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            let pinned = appState.chatModelQuickPicks.isPinned(model: model.id, provider: provider)
            Button {
                togglePin(model, provider: provider)
            } label: {
                Label(
                    pinned ? AppLocalization.string("Unpin") : AppLocalization.string("Pin"),
                    systemImage: pinned ? "pin.slash" : "pin"
                )
            }
        }
    }

    private var runtimeSelection: ModelPickerSelection {
        let runtime = appState.chatRuntimeState
        return ModelPickerSelection(model: runtime.model, provider: runtime.provider)
    }

    // As for the sheet's presentation in AppState, a confirmed runtime
    // rotation is not navigation. An empty composer becoming live is.
    private var pickerStillOwnsChat: Bool {
        let current = appState.composerDraftKeyOnScreen
        guard let pickerOwner, pickerOwner.dashboard == current.dashboard,
              pickerOwner.profile == current.profile else { return false }
        return pickerOwner == current || (!pickerOwner.isNewConversation && !current.isNewConversation
            && appState.leftChatIsChatOnScreen(pickerOwner.sessionID))
    }

    /// Rows switch once Hermes answered, one at a time, and not under
    /// another write.
    private var modelRowsLocked: Bool {
        appState.modelPickLocked || !pickerStillOwnsChat
            || !catalog.answered || switchingRow != nil || isApplyingReasoning || writingSpeed != nil || writingYolo != nil
            || writingApprovalMode != nil
    }

    /// A tapped row, or the search match Return picked.
    private func pick(_ model: ModelInfo, provider: ProviderInfo) {
        guard !modelRowsLocked else { return }
        // Stage synchronously: a first send must not race an enqueued switch.
        if appState.activeSessionId == nil {
            guard appState.stageNewChatModel(model.id, provider: provider.name) else { return }
            Haptics.selection()
            dismiss()
            return
        }
        let isSelected = selectedModel == model.id && provider.matches(selectedProvider)
        Haptics.selectionChanged(!isSelected)
        let previous = ModelPickerSelection(model: selectedModel, provider: selectedProvider)
        let selection = ModelPickerSelection(model: model.id, provider: provider.name)
        Task { @MainActor in await switchModel(to: selection, from: previous) }
    }

    private var runSettingsSection: some View {
        ModelPickerSection(title: AppLocalization.string("Run settings", table: .settings), symbol: "slider.horizontal.3", tint: .conduitAccent) {
            if ultrafastOffered == true || speed == .ultrafast {
                // Hermes offers Ultrafast for this model and account, so
                // the three speeds Desktop's picker has.
                VStack(alignment: .leading, spacing: 8) {
                    Text("Fast mode")
                        .accessibilityHidden(true)
                    Picker("Fast mode", selection: speedBinding) {
                        ForEach(ModelSpeed.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel(Text("Fast mode"))
                }
                .disabled(speedLocked)
            } else {
                Toggle("Fast mode", isOn: Binding(
                    get: { speed != .normal },
                    set: { speedBinding.wrappedValue = $0 ? .fast : .normal }
                ))
                .tint(.conduitAccent)
                .disabled(speedLocked)
            }
            if let profileMode {
                approvalModeControl(profileMode)
            } else {
                legacyYoloToggle
            }
            if let runSettingsError {
                Label(runSettingsError, systemImage: "exclamationmark.triangle.fill")
                    .scaledFont(.footnote)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// The speed shown: the one being written, else the session's.
    private var speed: ModelSpeed { writingSpeed ?? runtimeSpeed }

    /// Picking a speed writes it at once.
    private var speedBinding: Binding<ModelSpeed> {
        Binding(
            get: { speed },
            set: { new in Task { @MainActor in await applySpeed(new) } }
        )
    }

    /// One speed write at a time, and none while a model switch may drop
    /// Ultrafast.
    private var speedLocked: Bool { writingSpeed != nil || switchingRow != nil }

    /// The profile's approval mode as the chat's Hermes reports it; nil on
    /// a Hermes that reports none, which gets the YOLO switch instead.
    private var profileMode: ApprovalMode? {
        ApprovalMode(reported: appState.chatRuntimeState.approvalsMode)
    }

    /// Hermes' approval modes, as Hermes Desktop offers them: one pick for
    /// the profile, written at once. A chat's own YOLO (typed `/yolo`) shows
    /// under it while it's on, with a way to turn it off.
    @ViewBuilder
    private func approvalModeControl(_ reported: ApprovalMode) -> some View {
        let shown = writingApprovalMode ?? reported
        VStack(alignment: .leading, spacing: 6) {
            Text(AppLocalization.string("Approval mode", table: .settings))
                .accessibilityHidden(true)
            Picker(AppLocalization.string("Approval mode", table: .settings), selection: Binding(
                get: { shown },
                set: { mode in Task { @MainActor in await applyApprovalMode(mode) } }
            )) {
                ForEach(ApprovalMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(writingApprovalMode != nil || writingYolo != nil || switchingRow != nil)
            Text(approvalModeHelp(shown))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        }
        // Hermes' own word, not the pick still being written: the line stays
        // until an Off pick lands.
        if reported != .off, appState.chatRuntimeState.yolo {
            HStack(alignment: .firstTextBaseline) {
                Text(AppLocalization.string("YOLO is on for this chat, so it runs without asking.", table: .settings))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button(AppLocalization.string("Turn off")) {
                    Task { @MainActor in await applyYolo(false) }
                }
                .scaledFont(.footnote.weight(.semibold))
                // Every write waits for the others, as the model rows do (issue 3850).
                .disabled(writingYolo != nil || switchingRow != nil || writingApprovalMode != nil)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func approvalModeHelp(_ mode: ApprovalMode) -> String {
        switch mode {
        case .manual:
            return AppLocalization.string("Asks before every action that needs approval. Applies to every chat in this profile.", table: .settings)
        case .smart:
            return AppLocalization.string("Hermes judges each action and asks when it's risky. Applies to every chat in this profile.", table: .settings)
        case .off:
            return AppLocalization.string("Runs without asking. Applies to every chat in this profile.", table: .settings)
        }
    }

    /// The per-chat YOLO switch, for a Hermes that reports no approval mode.
    @ViewBuilder
    private var legacyYoloToggle: some View {
        Toggle("YOLO mode", isOn: Binding(
            get: { writingYolo ?? appState.chatRuntimeState.yolo },
            set: { enabled in Task { @MainActor in await applyYolo(enabled) } }
        ))
        .tint(.conduitAccent)
        .disabled(writingYolo != nil || switchingRow != nil || writingApprovalMode != nil)
        Text(AppLocalization.string("YOLO automatically approves tool actions for this conversation only. Set the profile default in Approvals & safety.", table: .settings))
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
    }

    /// Hermes auto-approves globally when the profile approval mode is "off", so
    /// a per-session YOLO write would do nothing.
    private var globalYoloFloor: Bool {
        appState.chatRuntimeState.approvalsMode?.lowercased() == "off"
    }

    private var visibleProviders: [ProviderInfo] {
        visibility.visible(catalog.providers)
    }

    private var runtimeSpeed: ModelSpeed {
        ModelSpeed(fast: appState.chatRuntimeState.fast, serviceTier: appState.chatRuntimeState.serviceTier)
    }

    /// Whether the selected model offers Ultrafast, from the catalog row's
    /// capabilities. Nil until the catalog says.
    private var ultrafastOffered: Bool? {
        catalog.providers.first { $0.matches(selectedProvider) }?.offersUltrafast(selectedModel)
    }

    /// The levels the model the chat runs takes on its route, or all of
    /// them where the catalog names none: a level is written to that model,
    /// which can be another than the row checked (an alias Hermes ran under
    /// its own name, a change made elsewhere).
    private var offeredReasoningLevels: [ReasoningEffortLevel] {
        let route = appState.modelRouteOnScreen
        return catalog.providers.row(named: route.provider)?.reasoningLevels(for: route.model) ?? ReasoningEffortLevel.allCases
    }

    private var rowFoundation: Color {
        Color.primary.opacity(0.05)
    }

    private var rowStroke: Color {
        Color.primary.opacity(0.07)
    }

    /// Hermes' models for this chat, kept for the sheet to open on next.
    /// A read that fails keeps the models shown, saying so: model options
    /// are supplementary to the session's state, but the list says it
    /// didn't load rather than that there are none.
    /// `refresh` is Refresh models: Hermes fetches every provider's live
    /// list first (issue 1807). The search, the open provider and the
    /// checked row stay as they are.
    private func loadModels(refresh: Bool = false) async {
        // A Refresh models under way has the newer answer coming; the
        // read runs after it, in case something changed meanwhile.
        guard refresh || !refreshingModels else {
            readAfterRefresh = true
            return
        }
        catalogRead += 1
        let read = catalogRead
        catalog.readStarted()
        let loaded = await appState.loadChatModelProviders(sessionId: appState.activeSessionId, refresh: refresh)
        // A read asked since has the newer answer.
        guard read == catalogRead else { return }
        guard let loaded else {
            // A plain read that fails after a failed refresh keeps the
            // refresh owed, so Try Again still asks for the live lists.
            refreshFailed = refresh || refreshFailed
            catalog.readFailed()
            return
        }
        refreshFailed = false
        // The highlighted match stays the same model when rows come or go
        // above it, so Return picks what the highlight showed.
        let before = searchMatches
        let held = before.indices.contains(highlightedMatch) ? before[highlightedMatch].id : nil
        let runtime = appState.chatRuntimeState
        let draft = appState.composerModelChoice
        catalog.hermesAnswered(loaded, display: modelProvidersIncludingCurrentSelection(
            loaded, model: draft?.model ?? runtime.model, provider: draft?.provider ?? runtime.provider
        ))
        if let held {
            highlightedMatch = searchMatches.firstIndex { $0.id == held } ?? 0
        }
        // A row being switched to keeps its checkmark.
        guard switchingRow == nil else { return }
        // So does a row switched to that Hermes ran under another id, while
        // the session still runs what it resolved to.
        if let switchedRow, !modelPickerShouldSwitch(
            switchedRow.selection,
            lastSwitched: switchedRow,
            runtimeModel: appState.chatRuntimeState.model,
            runtimeProvider: appState.chatRuntimeState.provider
        ) {
            selectedModel = switchedRow.selection.model
            selectedProvider = switchedRow.selection.provider
            return
        }
        selectedModel = draft?.model ?? appState.chatRuntimeState.model
        selectedProvider = draft?.provider ?? appState.chatRuntimeState.provider
    }

    /// An error row appears silently; tell VoiceOver what failed.
    private func announce(_ message: String?) {
        guard let message else { return }
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    /// Reasoning applies to the live agent at once, so a tap sends it without
    /// waiting for Apply.
    private func applyReasoning(_ level: ReasoningEffortLevel) async {
        guard switchingRow == nil else { return }
        // A level picked while one is being sent goes next; the last pick wins.
        guard !isApplyingReasoning else {
            queuedReasoning = level
            reasoningEffort = level.rawValue
            return
        }
        // Re-picking the live level sends nothing.
        guard ReasoningEffortLevel(runtimeEffort: appState.chatRuntimeState.reasoningEffort) != level
            || ReasoningEffortLevel(runtimeEffort: reasoningEffort) != level else { return }
        reasoningEffort = level.rawValue
        reasoningError = nil
        let sessionId = appState.activeSessionId
        isApplyingReasoning = true
        defer { isApplyingReasoning = false }
        let result = await appState.setReasoningEffort(level.rawValue)
        if result != .applied {
            // Back to the live level, which may have moved meanwhile.
            reasoningEffort = appState.chatRuntimeState.reasoningEffort.isEmpty ? "none" : appState.chatRuntimeState.reasoningEffort
        }
        if case .failed(let message) = result {
            reasoningError = message
            UIAccessibility.post(notification: .announcement, argument: message)
        }
        if let next = queuedReasoning {
            queuedReasoning = nil
            isApplyingReasoning = false
            // A level picked for another chat never reaches this one.
            guard appState.activeSessionId == sessionId else {
                reasoningEffort = appState.chatRuntimeState.reasoningEffort.isEmpty ? "none" : appState.chatRuntimeState.reasoningEffort
                return
            }
            await applyReasoning(next)
        }
    }

    /// A tapped row switches the model at once. A row Hermes wants
    /// confirmed asks first; a refused or failed switch leaves the
    /// checkmark on the model the session still runs.
    private func switchModel(
        to selection: ModelPickerSelection,
        from previous: ModelPickerSelection,
        confirmed: Bool = false
    ) async {
        // A switch waits for the other writes and they wait for it; the
        // Ultrafast fallback reads the speed the switch lands on.
        guard switchingRow == nil, !isApplyingReasoning, writingSpeed == nil, writingYolo == nil,
              writingApprovalMode == nil else { return }
        guard appState.activeSessionId != nil, pickerStillOwnsChat,
              !appState.modelPickLocked else { return }
        // A confirmed retry always re-sends: the runtime may have moved while
        // the alert was up, and the confirmation must reach Hermes.
        guard confirmed || modelPickerShouldSwitch(
            selection,
            lastSwitched: switchedRow,
            runtimeModel: appState.chatRuntimeState.model,
            runtimeProvider: appState.chatRuntimeState.provider
        ) else {
            selectedModel = selection.model
            selectedProvider = selection.provider
            return
        }
        modelError = nil
        modelNote = nil
        guard let client = appState.chatClient, let sessionId = appState.activeSessionId else {
            modelError = AppLocalization.string("Not connected to a conversation.")
            return
        }
        selectedModel = selection.model
        selectedProvider = selection.provider
        switchingRow = selection
        defer { switchingRow = nil }

        let result = await runModelPickerSwitch(to: selection.model, confirmed: confirmed) { confirmed in
            try await client.setModel(sessionId, model: selection.model, provider: selection.provider, confirmed: confirmed)
        }
        // Another chat opened meanwhile (which also takes this sheet down):
        // what Hermes took belongs to the chat the tap started in, not to the
        // runtime the composer now shows.
        guard appState.chatClient === client, appState.activeSessionId == sessionId else { return }
        switch result {
        case .switched(let model, let deferred):
            appState.updateChatRuntimeState {
                $0.model = model
                $0.provider = selection.provider
            }
            // A live pick supersedes the creation pick if this empty chat
            // later needs replacing before its first send.
            if appState.shownChat.newChatOpenedSessionID == sessionId {
                appState.shownChat.newChatModelChoice = AppState.NewChatModelDraft(
                    owner: appState.composerDraftKeyOnScreen, model: selection.model, provider: selection.provider
                )
            }
            // A new chat's baseline, shown or still being measured, was for
            // the last model's window: read it again for this one's.
            if appState.chatRuntimeState.contextMax == 0 || appState.chatRuntimeState.contextIsBaseline {
                Task { await appState.refreshContextUsage() }
            }
            switchedRow = ModelPickerSwitchedRow(selection: selection, resolvedModel: model)
            // Under the catalog's own provider names, so a model reached by
            // an alias is one recent row.
            let left = previous.model.isEmpty ? nil : ModelQuickPick(
                provider: catalog.providers.first { $0.matches(previous.provider) }?.name ?? previous.provider,
                model: previous.model
            )
            appState.updateChatModelQuickPicks {
                $0.recordSwitch(to: ModelQuickPick(provider: selection.provider, model: selection.model), from: left)
            }
            if deferred {
                modelNote = AppLocalization.string("Switches to \(model) when this reply finishes.", table: .settings)
            }
            if let fallback = modelPickerSpeedAfterSwitch(runtimeSpeed, ultrafastOffered: ultrafastOffered) {
                await applySpeed(fallback, unlocked: true)
            }
        case .needsConfirmation(let message):
            checkRunningModel(previous)
            pendingConfirmation = ModelPickerConfirmation(selection: selection, previous: previous, message: message)
        case .failed(let message):
            checkRunningModel(previous)
            modelError = message
        }
    }

    /// Puts the checkmark back on the model the session runs: the row
    /// checked before the tap, unless the model changed elsewhere meanwhile.
    private func checkRunningModel(_ previous: ModelPickerSelection) {
        let stillRunning = !modelPickerShouldSwitch(
            previous,
            lastSwitched: switchedRow,
            runtimeModel: appState.chatRuntimeState.model,
            runtimeProvider: appState.chatRuntimeState.provider
        )
        selectedModel = stillRunning ? previous.model : appState.chatRuntimeState.model
        selectedProvider = stillRunning ? previous.provider : appState.chatRuntimeState.provider
    }

    /// Picking a speed writes it at once; a failed write leaves the
    /// session's speed showing. `unlocked` lets a model switch write the
    /// Ultrafast fallback while it still holds the controls.
    private func applySpeed(_ new: ModelSpeed, unlocked: Bool = false) async {
        guard writingSpeed == nil, unlocked || switchingRow == nil, new != runtimeSpeed else { return }
        runSettingsError = nil
        guard let client = appState.chatClient, let sessionId = appState.activeSessionId else {
            runSettingsError = AppLocalization.string("Not connected to a conversation.")
            return
        }
        writingSpeed = new
        defer { writingSpeed = nil }
        do {
            try await client.setSpeed(sessionId, speed: new)
        } catch {
            guard appState.chatClient === client, appState.activeSessionId == sessionId else { return }
            runSettingsError = UserFacingError.message(for: error)
            return
        }
        guard appState.chatClient === client, appState.activeSessionId == sessionId else { return }
        appState.updateChatRuntimeState {
            $0.fast = new != .normal
            $0.serviceTier = new.serviceTier
        }
    }

    /// Picking an approval mode writes it at once, for the chat's profile.
    private func applyApprovalMode(_ mode: ApprovalMode) async {
        guard writingApprovalMode == nil, switchingRow == nil, mode != profileMode else { return }
        Haptics.selectionChanged(true)
        runSettingsError = nil
        writingApprovalMode = mode
        defer { writingApprovalMode = nil }
        // The composer banner sits behind this sheet; the failure is
        // reported here instead.
        if let message = await appState.setApprovalModeReportingFailure(mode) {
            runSettingsError = message
        }
    }

    /// Flipping YOLO writes it at once, for this conversation only.
    private func applyYolo(_ enabled: Bool) async {
        guard writingYolo == nil, switchingRow == nil, !globalYoloFloor, enabled != appState.chatRuntimeState.yolo else { return }
        runSettingsError = nil
        writingYolo = enabled
        defer { writingYolo = nil }
        // The composer banner sits behind this sheet; the failure is
        // reported here instead.
        if let message = await appState.setYoloModeReportingFailure(enabled)?.message {
            runSettingsError = message
        }
    }
}

struct ModelPickerSection<Content: View>: View {
    let title: String
    let symbol: String
    let tint: Color
    var flush = false
    private let content: Content

    init(title: String, symbol: String, tint: Color, flush: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.flush = flush
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionHeader(title: title, symbol: symbol, tint: tint)
            VStack(alignment: .leading, spacing: flush ? 0 : 14) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(flush ? 0 : 16)
            .settingsCard()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
