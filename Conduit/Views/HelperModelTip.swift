import SwiftUI

extension BotWorkSettings {
    /// What the bot's helper model does (Conduit for desktop's helperUse).
    enum HelperUse {
        /// Only picks who hears about a finding: the new way of working, on
        /// Automatic.
        case decides
        /// Reads what workstreams report and writes the Bot Chat a note,
        /// which a model that only decides can't.
        case reads
    }

    /// Nil where the helper has no job, it's switched off, or the host
    /// doesn't say.
    var helperUse: HelperUse? {
        guard isOn, unavailable == nil, let decision, let managedWork else { return nil }
        switch coordination {
        case .auto: return !decision.isOn ? nil : managedWork ? .decides : .reads
        case .ask: return managedWork ? nil : .reads
        case .off, nil: return nil
        }
    }

    /// Whether a bot with this many open workstreams could do with the tip on
    /// its helper: one is in use and none was picked.
    func wantsHelperTip(openWork: Int) -> Bool {
        openWork >= 2 && decision?.isAutomatic == true && helperUse != nil
    }
}

/// What the helper does for one bot, as its page says it.
struct HelperModelJob: Equatable {
    let use: BotWorkSettings.HelperUse
    let botName: String

    /// The row's name in Edit Bot > Work.
    var title: String {
        use == .decides ? AppLocalization.string("Decision Model", table: .bots) : AppLocalization.string("Watch Model", table: .bots)
    }

    var caption: String { DecisionModelControls.about(use, automatic: false, botName: botName) }
}

/// The models a coordination helper is best picked from, out of the ones
/// Hermes lists (its connected providers): models made only to decide first,
/// where one can do the job, then small, fast chat models. By name: Hermes
/// doesn't say how fast a model is, and a price only for some. Conduit for
/// desktop's `state/helperPicks.ts` has the same rules.
struct HelperModelPicks: Equatable {
    struct Pick: Equatable, Identifiable {
        let provider: String
        let model: String
        var id: String { VoiceJobModelSettingsSection.tag(provider: provider, model: model) }
    }

    private(set) var decide: [Pick] = []
    private(set) var chat: [Pick] = []

    var isEmpty: Bool { decide.isEmpty && chat.isEmpty }

    static let chatPicks = 3
    /// Where the plugin knows how to ask a decision model picked from the
    /// list (work_decision.PICKED), and how its models start there.
    private static let decidesAt = ["opencode-go": "jev-", "openrouter": "typesafe/jev-"]
    private static let small: Set<String> = ["flash", "mini", "nano", "haiku", "lite", "fast", "instant"]
    /// Small ones that don't chat.
    private static let other: Set<String> = [
        "image", "audio", "tts", "stt", "transcribe", "realtime", "live", "embed", "embedding", "embeddings", "video", "ocr", "guard",
        "rerank", "search", "research",
    ]

    /// One of each kind a provider, the bot's own provider first: its newest
    /// decision model, and the small one Hermes lists first. `decides`:
    /// whether a model that only decides can do the job.
    init(_ providers: [ProviderInfo], decides: Bool, isHidden: (_ model: String, _ provider: ProviderInfo) -> Bool = { _, _ in false }) {
        for provider in providers.filter(\.isCurrent) + providers.filter({ !$0.isCurrent }) where !provider.isSignedOut {
            let models = provider.models.map(\.id).filter { !provider.unavailableModels.contains($0) && !isHidden($0, provider) }
            if decides, let prefix = Self.decidesAt[provider.name],
               let newest = models.compactMap({ id in Self.version(id, after: prefix).map { (id, $0) } })
                   .max(by: { $0.1.lexicographicallyPrecedes($1.1) }) {
                decide.append(Pick(provider: provider.name, model: newest.0))
            }
            if chat.count < Self.chatPicks, let model = models.first(where: Self.isSmallChatModel) {
                chat.append(Pick(provider: provider.name, model: model))
            }
        }
    }

    /// "jev-1.16" is [1, 16]; nil for any other name.
    private static func version(_ model: String, after prefix: String) -> [Int]? {
        guard model.hasPrefix(prefix) else { return nil }
        let parts = model.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part in part.allSatisfy { $0.isASCII && $0.isNumber } ? Int(part) : nil }
        return numbers.count == parts.count ? numbers : nil
    }

    static func isSmallChatModel(_ model: String) -> Bool {
        let name = (model.split(separator: "/").last ?? "").lowercased()
        let words = Set(name.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init))
        return !words.isDisjoint(with: small) && words.isDisjoint(with: other)
    }
}

/// The Work panel's one-time tip on a bot's coordination helper: done for
/// good, for every bot, once it's closed, put off, or the helper's page has
/// opened from it. Kept in the app's own settings rather than by TipKit, which has
/// no answer of its own to wait for: this tip needs Hermes'. It takes turns
/// with the others in TipQueue.
@MainActor
@Observable
final class HelperModelTip {
    static let shared = HelperModelTip()
    nonisolated static let id = "HelperModelTip"
    nonisolated static let storageKey = "conduit.tips.helperModel.done"

    @ObservationIgnored private let defaults: UserDefaults
    private(set) var isDone: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isDone = defaults.bool(forKey: Self.storageKey)
    }

    func finish() {
        isDone = true
        defaults.set(true, forKey: Self.storageKey)
    }

    /// Workstreams open in a list Hermes just gave: one shown from the
    /// phone's copy says nothing yet. A call's own job isn't one the Bot Chat
    /// coordinates.
    nonisolated static func openWork(_ snapshot: BotWorkSnapshot?) -> Int {
        guard let snapshot, !snapshot.isKept else { return 0 }
        return snapshot.items.filter { $0.kind == .workstream && $0.fromCall.isEmpty && $0.isActive }.count
    }
}

/// What the helper does and what does it now, with the way to its page. It
/// changes nothing itself.
struct HelperModelTipCard: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let botName: String
    let use: BotWorkSettings.HelperUse
    let onChoose: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.conduitAccent)
                    .accessibilityHidden(true)
                Text(AppLocalization.string("Pick a helper for \(botName)’s workstreams", table: .bots))
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -14)
                .padding(.trailing, -12)
                .accessibilityLabel(Text(AppLocalization.string("Close")))
                .accessibilityIdentifier("tip.helperModel.close")
            }
            Text(verbatim: message)
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // One under the other where they don't fit side by side.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { buttons }
                VStack(alignment: .leading, spacing: 10) { buttons }
            }
        }
        .padding(14)
        .settingsCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tip.helperModel")
    }

    @ViewBuilder
    private var buttons: some View {
        Button(AppLocalization.string("Choose a helper model", table: .bots), action: onChoose)
            .buttonStyle(.settingsPrimary)
            .accessibilityIdentifier("tip.helperModel.choose")
        Button(AppLocalization.string("Not now"), action: onDismiss)
            .buttonStyle(.settings)
            .accessibilityIdentifier("tip.helperModel.notNow")
    }

    private var message: String {
        switch use {
        case .decides:
            AppLocalization.string("With several workstreams open, a helper model decides which of them should hear about a new finding. Until you pick one, that’s normally \(botName)’s main chat model. A decision model such as Jev or a small, fast chat model is enough: it doesn’t write replies or do the work.", table: .bots)
        case .reads:
            AppLocalization.string("With several workstreams open, a helper model reads what they report and tells \(botName) when one may affect another. Until you pick one, that’s normally \(botName)’s main chat model. A small, fast chat model is enough: it doesn’t do the work itself.", table: .bots)
        }
    }
}

/// The helper's page: the models that suit it, under its picker. A tap picks
/// one as the Model page does; its default and every other model stay there.
struct HelperModelSuggestions: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let providers: [ProviderInfo]
    let use: BotWorkSettings.HelperUse
    let choice: TaggedModelChoice
    let disabled: Bool
    let onSelect: (String) -> Void

    var body: some View {
        let picks = HelperModelPicks(providers, decides: use == .decides) { appState.modelVisibility.isHidden(model: $0, provider: $1) }
        if !picks.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(AppLocalization.string("Recommended"))
                    .scaledFont(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                group(AppLocalization.string("Decision models", table: .bots), picks.decide)
                group(AppLocalization.string("Small, fast chat models", table: .bots), picks.chat)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func group(_ title: String, _ picks: [HelperModelPicks.Pick]) -> some View {
        if !picks.isEmpty {
            Text(verbatim: title)
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 6)
            ForEach(picks) { pick in
                if let provider = providers.first(where: { $0.name == pick.provider }),
                   let model = provider.models.first(where: { $0.id == pick.model }) {
                    row(provider, model)
                }
            }
        }
    }

    private func row(_ provider: ProviderInfo, _ model: ModelInfo) -> some View {
        let picked = choice.isPicked(provider, model, in: providers)
        return Button {
            Haptics.selection()
            onSelect(choice.tag(for: provider, model, in: providers))
        } label: {
            HStack(spacing: 10) {
                ProviderLogoView(provider: provider, size: 18)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: provider.title(for: model, hiding: appState.modelVisibility))
                        .scaledFont(.subheadline)
                        .foregroundStyle(.primary)
                    Text(verbatim: provider.title)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if picked {
                    Image(systemName: "checkmark")
                        .scaledFont(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.conduitAccent)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityAddTraits(picked ? .isSelected : [])
        .accessibilityIdentifier("helperModel.suggestion.\(model.id)")
    }
}
