import SwiftUI

/// Settings search (docs/FEATURE_MAP.md, Settings search): a field on
/// Settings home that finds a setting by the words its row shows, on home
/// and on the pages under it, and opens its page on the card it's in.
///
/// What each page draws comes from SettingsSearchIndex.swift, which
/// scripts/settings_search_index.py reads from the pages' own sources;
/// home's rows and the config pages' fields are read where they're built.
enum SettingsSearch {
    /// Words a page shows: a catalog key, or a String shown as written.
    enum Words: Hashable {
        case key(String, LocalizationTable? = nil)
        case verbatim(String)

        /// The catalog key, or the words as written.
        var key: String {
            switch self {
            case .key(let key, _): return key
            case .verbatim(let text): return text
            }
        }

        var text: String {
            switch self {
            case .key(let key, let table):
                return AppLocalization.string(String.LocalizationValue(key), table: table)
            case .verbatim(let text):
                return text
            }
        }
    }

    /// A card on a Settings page: its title, the cards it's drawn inside
    /// (outermost first: a card on a page one of their rows opens, too), and
    /// the labels of its rows, with the choices a row's picker offers where
    /// they're written out.
    struct Card {
        let page: SettingsDestination
        let title: Words
        let within: [Words]
        let rows: [Words]
        var choices: [Words: [Words]] = [:]
    }

    /// One thing the field can find.
    struct Result: Identifiable, Hashable {
        let id: String
        /// What the row says.
        let label: String
        /// Where it is: its page, then the cards it's in.
        let place: [String]
        /// The page it opens; nil for a home row that opens a sheet.
        let page: SettingsDestination?
        /// The home row it is, when it's one.
        let homeRow: String?
        /// The cards (or rows) to land on, the setting's own first, then the
        /// ones it falls back to when that isn't drawn.
        let anchors: [String]
        /// Other words it's found by (a caption, a page's detail line).
        var words: [String] = []
        /// Who it's for and where it's kept (SettingsScope); nil where it
        /// sets nothing, or for a page whose settings differ.
        var scope: String?
    }

    /// Lowercased, without accents: "Réglages" finds "reglages".
    static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// The results, folded once: what a keystroke searches (issue 4581).
    struct Index {
        let results: [Result]
        fileprivate let labels: [String]
        fileprivate let haystacks: [String]

        init(_ results: [Result]) {
            let folded = results.map { SettingsSearch.folded($0.label) }
            self.results = results
            labels = folded
            haystacks = results.indices.map { index in
                let result = results[index]
                return ([folded[index]] + result.place.map(SettingsSearch.folded) + result.words.map(SettingsSearch.folded))
                    .joined(separator: "\n")
            }
        }
    }

    /// Keeps the index while what it's built from stays the same: a
    /// keystroke, or a publish while the field is open, searches the one
    /// built, as nothing it reads changes between keystrokes (issue 4581).
    /// A class, so the view's body can fill it without an update.
    /// The kept config schema in a few characters, for the index's key:
    /// it changes with any field, label or choice, and only then. Read
    /// from the same copy the index is built from, so the two can't
    /// disagree while a new answer is still being written (issue 4581's
    /// review).
    static func schemaFingerprint(_ schema: [String: Any]?) -> String {
        guard let schema else { return "-" }
        guard let data = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]) else { return "?" }
        var hasher = Hasher()
        hasher.combine(data)
        return "\(data.count):\(hasher.finalize())"
    }

    final class IndexCache {
        private var key: String?
        private var index: Index?

        func index(for key: String, build: () -> [Result]) -> Index {
            if let index, self.key == key { return index }
            let built = Index(build())
            self.key = key
            index = built
            return built
        }
    }

    /// The results for `query`: every typed word in the label, the place or
    /// the other words, the ones whose label starts with the query first,
    /// then a label word starting with it, then the label holding it.
    static func search(_ results: [Result], query: String) -> [Result] {
        search(Index(results), query: query)
    }

    static func search(_ index: Index, query: String) -> [Result] {
        let words = folded(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first else { return [] }
        let whole = words.joined(separator: " ")
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—/&·,.()\"'“”‘’«»„「」"))
        var scored: [(result: Result, score: Int, order: Int)] = []
        for (order, result) in index.results.enumerated() {
            let label = index.labels[order]
            guard words.allSatisfy({ index.haystacks[order].contains($0) }) else { continue }
            let score: Int
            if label.hasPrefix(whole) {
                score = 0
            } else if label.components(separatedBy: separators).contains(where: { $0.hasPrefix(first) }) {
                score = 1
            } else if label.contains(first) {
                score = 2
            } else {
                score = 3
            }
            scored.append((result, score, order))
        }
        var seen = Set<String>()
        return scored
            .sorted { $0.score != $1.score ? $0.score < $1.score : $0.order < $1.order }
            .map(\.result)
            // The same row reached two ways (a card drawn on two pages'
            // paths) is listed once.
            .filter { seen.insert($0.id).inserted }
    }

    /// The results the generated cards give, on the pages home lists
    /// (`pageTitles`, each page's row title on home).
    static func cardResults(pageTitles: [SettingsDestination: String], scopes: [SettingsDestination: SettingsScopes] = [:], excluding: Set<Words> = []) -> [Result] {
        var results: [Result] = []
        // A title two cards on a page share (Models, on the page and on the
        // Custom endpoint page it opens) can't tell them apart: such a card
        // lands on the cards around it.
        var placesByTitle: [SettingsDestination: [Words: Set<[Words]>]] = [:]
        for card in cards { placesByTitle[card.page, default: [:]][card.title, default: []].insert(card.within) }
        for card in cards {
            guard let pageTitle = pageTitles[card.page], !excluding.contains(card.title) else { continue }
            let title = card.title.text
            let within = card.within.map(\.text)
            let pageScopes = scopes[card.page]
            let withinKeys = card.within.map(\.key)
            let fallback = pageFallbacks[card.page].map(\.text)
            let shared = (placesByTitle[card.page]?[card.title]?.count ?? 0) > 1 && !card.within.isEmpty
            let anchors = (shared ? [] : [title]) + within.reversed() + (fallback.map { [$0] } ?? [])
            let place = [pageTitle] + within
            let path = ([String(describing: card.page)] + within + [title]).joined(separator: "›")
            // A row named like its card (Theme's picker) is the card's result,
            // found by its choices too.
            let ownRow = card.rows.first { $0.text == title }
            let ownChoices = ownRow.flatMap { card.choices[$0] }?.map(\.text) ?? []
            results.append(Result(id: "card:" + path, label: title, place: place, page: card.page, homeRow: nil, anchors: anchors, words: ownChoices,
                                  scope: pageScopes?.result(card: card.title.key, within: withinKeys)))
            for row in card.rows {
                let label = row.text
                guard label != title else { continue }
                let choices = (card.choices[row] ?? []).map(\.text)
                results.append(Result(id: "row:" + path + "›" + label, label: label, place: place + [title], page: card.page, homeRow: nil, anchors: anchors, words: choices,
                                      scope: pageScopes?.result(row: row.key, card: card.title.key, within: withinKeys)))
            }
        }
        return results
    }

    /// A card of a config page's fields, under its title if it has one.
    struct FieldCard {
        let title: String?
        let fields: [ProfileSettingField]
        /// Choices the page offers that the field's own list lacks until
        /// Hermes says (Chat's built-in personalities), by field key.
        var extraChoices: [String: [String]] = [:]
    }

    /// The fields as this Hermes's page draws them: the ones its schema
    /// lacks left out, and the choices it reports filled in, as
    /// ProfileConfigSettingsPage does.
    static func shown(_ sections: [FieldCard], schema: ProfileConfigSchema) -> [FieldCard] {
        sections.map { FieldCard(title: $0.title, fields: $0.fields.compactMap { $0.resolved(with: schema) }, extraChoices: $0.extraChoices) }
    }

    /// A config page's fields (Approvals & safety, Memory, Advanced): each
    /// found by its label and what it does, landing on its row.
    static func fieldResults(page: SettingsDestination, pageTitle: String, sections: [FieldCard], scope: String? = nil) -> [Result] {
        sections.flatMap { section -> [Result] in
            section.fields.map { field -> Result in
                Result(
                    id: "field:\(page):\(field.key)",
                    label: field.label,
                    place: [pageTitle] + (section.title.map { [$0] } ?? []),
                    page: page,
                    homeRow: nil,
                    anchors: [field.label] + (section.title.map { [$0] } ?? []),
                    words: [field.help] + field.choices + (section.extraChoices[field.key] ?? []).flatMap { [$0, ProfileConfigValueDisplay.label(forFieldKey: field.key, $0)] },
                    scope: scope
                )
            }
        }
    }
}

// MARK: - Landing on a result

/// Where Settings search is landing on the page it opened: the first of
/// `anchors` drawn, the setting's own card as soon as it's drawn, a card it
/// falls back to once the page has stopped drawing for a moment (its rows
/// have arrived, and the setting isn't among them). A page that draws its
/// rows in two goes (its own, then Hermes' answer) can still bring the
/// setting after that: within the first few seconds it's landed on then.
/// Nothing drawn after a few seconds leaves the page as it opened.
@MainActor
final class SettingsLanding: ObservableObject {
    let page: SettingsDestination
    let anchors: [String]
    /// The anchor to land on, once chosen.
    @Published private(set) var target: String?
    private var drawn = Set<String>()
    private var claimed = false
    private var finished = false
    /// Landed on a fallback; the setting itself is still taken if it comes.
    private var onFallback = false
    private var expired = false
    private var settle: Task<Void, Never>?
    private var timeout: Task<Void, Never>?

    /// How long the page draws nothing new before a fallback is taken: a
    /// page that reads Hermes first draws its rows a moment later.
    private static let settleDelay: Duration = .seconds(1)
    private static let giveUpDelay: Duration = .seconds(4)

    init(page: SettingsDestination, anchors: [String]) {
        self.page = page
        self.anchors = anchors
        timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.giveUpDelay)
            guard let self, !Task.isCancelled else { return }
            self.expired = true
            self.finish(self.best)
        }
    }

    func drew(_ anchor: String) {
        // The setting arriving after its fallback was landed on.
        if onFallback, !expired, anchor == anchors.first {
            onFallback = false
            claimed = false
            target = anchor
            return
        }
        guard !finished, anchors.contains(anchor) else { return }
        drawn.insert(anchor)
        if anchor == anchors.first { return finish(anchor) }
        settle?.cancel()
        settle = Task { [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled else { return }
            self?.finish(self?.best)
        }
    }

    func erased(_ anchor: String) {
        drawn.remove(anchor)
    }

    /// True for the one view that takes the landing: a title drawn twice on
    /// a page is marked once. `published` is the target as `$target` sent it,
    /// which arrives before `target` itself is stored.
    func claim(_ anchor: String, published: String?? = nil) -> Bool {
        guard anchor == (published ?? target), !claimed else { return false }
        claimed = true
        return true
    }

    private var best: String? { anchors.first(where: drawn.contains) }

    private func finish(_ anchor: String?) {
        guard !finished else { return }
        finished = true
        settle?.cancel()
        onFallback = anchor != nil && anchor != anchors.first
        // The give-up timer keeps running after a fallback, ending the wait
        // for the setting itself.
        if !onFallback { timeout?.cancel() }
        target = anchor
    }
}

private struct SettingsLandingKey: EnvironmentKey {
    static let defaultValue: SettingsLanding? = nil
}

private struct SettingsScrollKey: EnvironmentKey {
    static let defaultValue: ScrollViewProxy? = nil
}

extension EnvironmentValues {
    /// Set on a page Settings search opened.
    var settingsLanding: SettingsLanding? {
        get { self[SettingsLandingKey.self] }
        set { self[SettingsLandingKey.self] = newValue }
    }

    /// The page's scroll position, for landing.
    var settingsScroll: ScrollViewProxy? {
        get { self[SettingsScrollKey.self] }
        set { self[SettingsScrollKey.self] = newValue }
    }
}

/// Makes a card or row something Settings search can land on: scrolled to
/// the middle, marked for a moment (still with Reduce Motion), and VoiceOver
/// moved to it, or to what `focus` names (a card's header), so it reads the
/// setting.
private struct SettingsSearchAnchor: ViewModifier {
    let title: String?
    /// Moves VoiceOver to the card's own header; nil focuses this view.
    let focus: (() -> Void)?
    @Environment(\.settingsLanding) private var landing
    @Environment(\.settingsScroll) private var scroll
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var focused: Bool
    @State private var marked = false
    /// The landing under way here, stopped when the setting itself takes
    /// over from this fallback.
    @State private var landingTask: Task<Void, Never>?

    /// How long the mark stays.
    private static let markDuration: Duration = .seconds(2.4)

    @ViewBuilder
    func body(content: Content) -> some View {
        if let title, let landing, landing.anchors.contains(title) {
            anchored(content, title: title, landing: landing)
        } else {
            content
        }
    }

    private func anchored(_ content: Content, title: String, landing: SettingsLanding) -> some View {
        content
            .id(SettingsSearchAnchor.id(title))
            // A row lands with VoiceOver on it, its controls read from the
            // first (a card moves VoiceOver to its header instead).
            .accessibilityElement(children: .contain)
            .accessibilityFocused($focused)
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.conduitAccent.opacity(0.10))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.conduitAccent, lineWidth: 2))
                    .padding(-6)
                    .opacity(marked ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onAppear { landing.drew(title) }
            .onDisappear { landing.erased(title) }
            .onReceive(landing.$target) { target in
                if target != title, let running = landingTask {
                    running.cancel()
                    landingTask = nil
                    marked = false
                }
                guard target == title, landing.claim(title, published: target) else { return }
                land(title)
            }
    }

    private func land(_ title: String) {
        landingTask = Task { @MainActor in
            // After the push has settled, so the scroll and VoiceOver's move
            // aren't undone by the page arriving.
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            if reduceMotion {
                scroll?.scrollTo(SettingsSearchAnchor.id(title), anchor: .center)
                marked = true
            } else {
                withAnimation(.easeInOut(duration: 0.35)) {
                    scroll?.scrollTo(SettingsSearchAnchor.id(title), anchor: .center)
                    marked = true
                }
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            if let focus { focus() } else { focused = true }
            try? await Task.sleep(for: Self.markDuration)
            guard !Task.isCancelled else { return }
            if reduceMotion {
                marked = false
            } else {
                withAnimation(.easeOut(duration: 0.6)) { marked = false }
            }
        }
    }

    static func id(_ title: String) -> String { "settings-search:" + title }
}

extension View {
    /// A card or row Settings search can land on, by its title as shown.
    func settingsSearchAnchor(_ title: String?, focus: (() -> Void)? = nil) -> some View {
        modifier(SettingsSearchAnchor(title: title, focus: focus))
    }
}

// MARK: - The field and its results

/// Settings home's search field, always at the top, as the desktop's.
struct SettingsSearchField: View {
    @Binding var query: String
    var focused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(AppLocalization.string("Search settings", table: .settings), text: $query)
                .textFieldStyle(.plain)
                .scaledFont(.subheadline)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused(focused)
                .onSubmit { focused.wrappedValue = false }
                .accessibilityAddTraits(.isSearchField)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Clear search"))
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(minHeight: 40)
        .conduitGlassSurface(cornerRadius: 20)
    }
}

/// What a Settings search found, in place of Settings home: each setting
/// with where it is, a row that opens its page on it. VoiceOver hears how
/// many there are as the list changes.
struct SettingsSearchResults: View {
    let results: [SettingsSearch.Result]
    let query: String
    let open: (SettingsSearch.Result) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(summary)
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
            if !results.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                        Button {
                            Haptics.selection()
                            open(result)
                        } label: {
                            SettingsSearchResultRow(result: result, first: index == 0)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(result.label)
                        .accessibilityValue((result.place + [result.scope].compactMap { $0 }).joined(separator: ", "))
                    }
                }
                .settingsCard()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: [query, summary]) {
            // Once typing pauses, so it doesn't talk over each letter.
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            AccessibilityNotification.Announcement(summary).post()
        }
    }

    private var summary: String {
        results.isEmpty
            ? AppLocalization.string("No matching settings for “\(query.trimmingCharacters(in: .whitespaces))”", table: .settings)
            : AppLocalization.string("Matching settings: \(results.count)", table: .settings)
    }
}

private struct SettingsSearchResultRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let result: SettingsSearch.Result
    let first: Bool

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: result.label)
                    .scaledFont(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(verbatim: result.place.joined(separator: " › "))
                    .scaledFont(.subheadline)
                    .foregroundStyle(Color.primary.opacity(0.58))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                if let scope = result.scope {
                    Text(verbatim: scope)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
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
            if !first { V2RowDivider(leadingInset: 16) }
        }
    }
}
