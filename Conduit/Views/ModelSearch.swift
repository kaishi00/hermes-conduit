//
//  ModelSearch.swift
//  Conduit
//
//  Searching a model catalog from the model pickers (#1388). Several
//  providers often serve the same model, so a result always carries the
//  provider it comes from and shows it.
//

import GameController
import SwiftUI

/// What the user typed into a model search. Every word has to appear in the
/// model's id or label or in its provider's names, so "sonnet openrouter"
/// narrows a model several providers serve down to one of them.
struct ModelSearchQuery {
    let words: [String]

    init(_ text: String) {
        words = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    var isEmpty: Bool { words.isEmpty }

    func matches(_ fields: [String?]) -> Bool {
        let haystack = fields.compactMap { $0?.lowercased() }
        return words.allSatisfy { word in haystack.contains { $0.contains(word) } }
    }
}

/// One model a search found, with the provider row that serves it.
struct ModelSearchMatch: Equatable, Identifiable {
    let provider: ProviderInfo
    let model: ModelInfo

    var id: String { "\(provider.name)\u{1F}\(model.id)" }
}

/// The models matching `query`, in catalog order. Empty for an empty query.
func modelSearchMatches(in providers: [ProviderInfo], query: String) -> [ModelSearchMatch] {
    let search = ModelSearchQuery(query)
    guard !search.isEmpty else { return [] }
    return providers.flatMap { provider in
        provider.models.compactMap { model in
            search.matches([model.id, model.label, provider.name, provider.displayName] + provider.aliases)
                ? ModelSearchMatch(provider: provider, model: model)
                : nil
        }
    }
}

/// The keyboard-highlighted result after an arrow key, kept on the list.
func modelSearchHighlight(_ index: Int, moving step: Int, count: Int) -> Int {
    guard count > 0 else { return 0 }
    return min(max(index + step, 0), count - 1)
}

/// Whether a picker's search field takes focus when it opens: on a Mac or
/// with a hardware keyboard, where typing comes first. A touch-only phone
/// keeps its keyboard down, since the sheet is often opened for reasoning.
func modelSearchFocusesOnOpen(
    onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac,
    hardwareKeyboard: Bool = GCKeyboard.coalesced != nil
) -> Bool {
    onMac || hardwareKeyboard
}

/// A search result's text: the model, then the provider serving it, with
/// its logo (Eric 2026-11-20: the sheet's first screen showed a cube for
/// every provider).
struct ModelSearchResultText: View {
    let title: String
    var detail: String?
    let provider: String
    var logo: ProviderInfo?

    var body: some View {
        // The provider's logo leads, the model over its provider (desktop
        // issue 1158, as the desktop's rows draw them).
        HStack(spacing: 10) {
            Group {
                if let logo {
                    ProviderLogoView(provider: logo, size: 18)
                } else {
                    Image(systemName: "cube.transparent")
                        .scaledFont(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 30, height: 30)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                // Cut in the middle, so ids that share a long prefix keep
                // the end that tells them apart.
                Text(verbatim: title)
                    .scaledFont(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: provider)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let detail, !detail.isEmpty, detail != title {
                    Text(verbatim: detail)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
    }
}

/// Pinned and recent models as tiles, two to a row (desktop issue 1158,
/// layout B, Eric 2026-12-05): the Model sheet's and every Model page's.
/// Settings search finds it by its title, as a ConduitSettingsSection
/// (scripts/settings_search_index.py reads both).
struct ModelQuickPickGrid<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    /// Settings search moves VoiceOver to the header when it lands here.
    @AccessibilityFocusState private var headerFocused: Bool

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionHeader(title: title, symbol: "pin", tint: .conduitAccent)
                .accessibilityFocused($headerFocused)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                content
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsSearchAnchor(title) { headerFocused = true }
        .accessibilityIdentifier("modelPicker.quickPicks")
    }
}

/// One tile of the Pinned and recent grid: the provider's logo and Pin on
/// top, the model over its provider; the model in use tinted and checked.
struct ModelQuickPickTile: View {
    let title: String
    let provider: ProviderInfo
    var note: String? = nil
    let isSelected: Bool
    var isSwitching = false
    let isPinned: Bool
    /// A switch or a catalog read holds the pick; Pin stays open.
    var pickDisabled = false
    let onPick: () -> Void
    let onTogglePin: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    /// Several providers serve one model, so VoiceOver's Pin names both.
    private var spokenName: String { "\(title), \(provider.title)" }

    var body: some View {
        Button(action: onPick) {
            VStack(alignment: .leading, spacing: 2) {
                ProviderLogoView(provider: provider, size: 16)
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.bottom, 6)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(isSelected ? Color.conduitAccent : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: note.map { "\(provider.title) · \($0)" } ?? provider.title)
                    .scaledFont(.caption)
                    .foregroundStyle(isSelected ? Color.conduitAccent.opacity(0.85) : .secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 12)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .opacity(pickDisabled && !isSelected ? 0.6 : 1)
        }
        .buttonStyle(.plain)
        .disabled(pickDisabled)
        .background(
            isSelected ? Color.conduitAccent.opacity(colorScheme == .dark ? 0.16 : 0.1) : Color.primary.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isSelected ? Color.conduitAccent : Color.primary.opacity(0.07), lineWidth: isSelected ? 1.5 : 0.5)
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 0) {
                if isSwitching {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(AppLocalization.string("Switching model", table: .settings))
                } else if isSelected {
                    Image(systemName: "checkmark")
                        .scaledFont(.caption.weight(.bold))
                        .foregroundStyle(Color.conduitAccent)
                        .accessibilityHidden(true)
                }
                Button(action: onTogglePin) {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .scaledFont(.footnote)
                        .foregroundStyle(isPinned ? Color.conduitAccent : Color.secondary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: isPinned
                    ? AppLocalization.string("Unpin \(spokenName)", table: .settings)
                    : AppLocalization.string("Pin \(spokenName)", table: .settings)))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The search text as a model id the catalog doesn't list (issue 2841): a
/// model a provider serves but doesn't list, a preview its catalog lags
/// behind, or a snapshot id for the alias it shows. One word only, as a
/// model id never has a space; nil otherwise.
func modelSearchTypedID(_ query: String) -> String? {
    let id = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty, !id.contains(where: \.isWhitespace) else { return nil }
    return id
}

/// The providers a typed model id can be put on: every one that doesn't
/// already list that exact id (its listed row is the pick there), the
/// provider holding the current pick first.
func modelSearchTypedIDProviders(_ providers: [ProviderInfo], id: String, preferred: String?) -> [ProviderInfo] {
    let offered = providers.filter { provider in
        !provider.models.contains { $0.id.caseInsensitiveCompare(id) == .orderedSame }
    }
    guard let preferred, !preferred.isEmpty,
          let first = offered.first(where: { $0.name == preferred }) ?? offered.first(where: { $0.matches(preferred) })
    else { return offered }
    return [first] + offered.filter { $0.name != first.name }
}

/// "Use “…” as a model ID", under a picker's search matches: its menu names
/// the providers, and choosing one picks the typed id there as a listed
/// row would be picked. Hermes checks it like any other pick.
struct ModelTypedIDMenu: View {
    let id: String
    let providers: [ProviderInfo]
    /// A provider hidden with Edit, marked Hidden as its search rows are.
    var isHidden: (ProviderInfo) -> Bool = { _ in false }
    let onPick: (ProviderInfo, ModelInfo) -> Void

    var body: some View {
        Menu {
            Section(AppLocalization.string("Provider")) {
                ForEach(providers, id: \.name) { provider in
                    Button {
                        Haptics.selection()
                        onPick(provider, ModelInfo(id: id, label: nil, reasoningCapable: false))
                    } label: {
                        Text(verbatim: isHidden(provider) ? provider.title + " · " + AppLocalization.string("Hidden") : provider.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "character.cursor.ibeam")
                    .foregroundStyle(Color.conduitAccent)
                    .accessibilityHidden(true)
                Text(verbatim: AppLocalization.string("Use “\(id)” as a model ID", table: .settings))
                    .scaledFont(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Image(systemName: "chevron.up.chevron.down")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("modelSearch.typedID")
    }
}
