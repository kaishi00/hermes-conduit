//
//  DictationVocabulary.swift
//  Conduit
//
//  The person's dictation words (DictationCustomWords) and corrections:
//  what speech to text heard and what they meant, learned from their own
//  edits of a dictation or typed in Settings (issue 4858). One list per
//  Hermes, kept by the plugin (`/dictation/vocabulary`, plugin 0.298+, notifier#1708) so
//  the iPhone, the iPad and Conduit for desktop share it and Hermes' own
//  speech to text reads it too; this device keeps a copy for dictating
//  without a connection, and the whole list on a Hermes without the route.
//
//  Every engine is told the words and each correction's written form as
//  hints; the corrections then fix what comes back, after any engine, and
//  every live call is told both.
//

import Foundation
import OSLog

private let vocabularyLog = Logger(subsystem: "com.milim.relay", category: "DictationVocabulary")

/// What speech to text heard, and how the person writes it.
struct DictationCorrection: Codable, Hashable, Identifiable {
    var heard: String
    var written: String

    var id: String { heard.lowercased() }
}

enum DictationCorrections {
    static let preferenceKey = "conduit.dictation.corrections"
    static let maximumCount = 100

    static func load(defaults: UserDefaults = .standard) -> [DictationCorrection] {
        guard let data = defaults.data(forKey: preferenceKey),
              let pairs = try? JSONDecoder().decode([DictationCorrection].self, from: data) else { return [] }
        return canonicalized(pairs)
    }

    static func save(_ pairs: [DictationCorrection], defaults: UserDefaults = .standard) {
        let pairs = canonicalized(pairs)
        if pairs.isEmpty {
            defaults.removeObject(forKey: preferenceKey)
        } else if let data = try? JSONEncoder().encode(pairs) {
            defaults.set(data, forKey: preferenceKey)
        }
    }

    /// One pair as it is kept, or nil for one that changes nothing.
    static func canonicalized(_ pair: DictationCorrection) -> DictationCorrection? {
        let heard = DictationCustomWords.canonicalized(pair.heard)
        let written = DictationCustomWords.canonicalized(pair.written)
        guard !heard.isEmpty, !written.isEmpty, heard != written else { return nil }
        return DictationCorrection(heard: heard, written: written)
    }

    /// Pairs in order; a later one for the same heard words (ignoring
    /// case) replaces the earlier, and the newest are kept past the limit,
    /// as the plugin keeps them.
    static func canonicalized(_ pairs: [DictationCorrection]) -> [DictationCorrection] {
        var result: [DictationCorrection] = []
        for pair in pairs {
            guard let pair = canonicalized(pair) else { continue }
            result.removeAll { $0.id == pair.id }
            result.append(pair)
        }
        return Array(result.suffix(maximumCount))
    }

    /// `text` with every correction made: the heard words found whole
    /// (ignoring case), the longest first, each part of the text changed
    /// at most once. Words in scripts written without spaces (Chinese,
    /// Japanese) match anywhere; others only as whole words, so "con"
    /// never changes inside "content".
    static func apply(_ text: String, corrections: [DictationCorrection] = load()) -> String {
        guard !text.isEmpty, !corrections.isEmpty else { return text }
        var matches: [(range: Range<String.Index>, written: String)] = []
        for pair in corrections.sorted(by: { $0.heard.count > $1.heard.count }) {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let found = text.range(of: pair.heard, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                searchStart = found.upperBound
                guard isWhole(found, in: text),
                      !matches.contains(where: { $0.range.overlaps(found) }),
                      text[found] != pair.written else { continue }
                matches.append((found, pair.written))
            }
        }
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = text.startIndex
        for match in matches.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            result += text[cursor..<match.range.lowerBound]
            result += match.written
            cursor = match.range.upperBound
        }
        result += text[cursor...]
        return result
    }

    private static func isWhole(_ range: Range<String.Index>, in text: String) -> Bool {
        if range.lowerBound > text.startIndex,
           let first = text[range].first, DictationWordChars.isSpaced(first),
           DictationWordChars.isSpaced(text[text.index(before: range.lowerBound)]) {
            return false
        }
        if range.upperBound < text.endIndex,
           let last = text[range].last, DictationWordChars.isSpaced(last),
           DictationWordChars.isSpaced(text[range.upperBound]) {
            return false
        }
        return true
    }
}

/// Characters of words written with spaces between them (Latin, Cyrillic,
/// digits...), as opposed to Chinese, Japanese and Thai, whose characters
/// each stand alone.
enum DictationWordChars {
    static func isWord(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    static func isSpaced(_ character: Character) -> Bool {
        isWord(character) && !isUnspaced(character)
    }

    static func isUnspaced(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value else { return false }
        switch scalar {
        case 0x0E00...0x0EFF,   // Thai, Lao
             0x1000...0x109F,   // Myanmar
             0x1780...0x17FF,   // Khmer
             0x3040...0x30FF,   // Hiragana, Katakana
             0x3400...0x4DBF,   // CJK Extension A
             0x4E00...0x9FFF,   // CJK Unified Ideographs
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0x20000...0x3FFFF: // CJK Extensions B and later
            return true
        default:
            return false
        }
    }
}

struct DictationVocabularyEdits: Equatable {
    var addWords: [String]
    var removeWords: [String]
    var setCorrections: [DictationCorrection]
    var removeCorrections: [String]

    var isEmpty: Bool {
        addWords.isEmpty && removeWords.isEmpty && setCorrections.isEmpty && removeCorrections.isEmpty
    }

    func body(hermesID: String) -> [String: Any] {
        [
            "hermes_id": hermesID,
            "add_words": addWords,
            "remove_words": removeWords,
            "set_corrections": setCorrections.map {
                ["heard": $0.heard, "written": $0.written] as [String: Any]
            },
            "remove_corrections": removeCorrections,
        ]
    }
}

struct DictationVocabularyHostState {
    var words: [String]
    var corrections: [DictationCorrection]
    var hermesID: String?
    var supportsEdits: Bool
}

enum DictationVocabulary {
    static let capability = "dictation-vocabulary"
    static let editsCapability = "dictation-vocabulary-edits"
    static let path = "/api/plugins/conduit_push/dictation/vocabulary"
    static let editsPath = "/api/plugins/conduit_push/dictation/vocabulary/edits"
    static let learnPath = "/api/plugins/conduit_push/dictation/corrections"

    /// What every engine is told to expect: the words, then each
    /// correction's written form, at most `DictationCustomWords.maximumCount`.
    static func hints(
        words: [String] = DictationCustomWords.load(),
        corrections: [DictationCorrection] = DictationCorrections.load()
    ) -> [String] {
        DictationCustomWords.canonicalized(words + corrections.map(\.written))
    }

    /// The live calls' note: the user's own names and terms, and what a
    /// transcript of them often gets wrong. Written for the model, so not
    /// localized; "" without any.
    static func liveCallNote(
        words: [String] = DictationCustomWords.load(),
        corrections: [DictationCorrection] = DictationCorrections.load(),
        limit: Int = 1_200
    ) -> String {
        let listed = hints(words: words, corrections: corrections)
        guard !listed.isEmpty else { return "" }
        var note = "\nThe user's own words: names and terms they use, written the way they write them. When you hear something close to one, it's that one: say it that way and write it that way in anything you pass on (a job, a request, a card): "
        note += listed.map { "\"\($0)\"" }.joined(separator: ", ") + "."
        if !corrections.isEmpty {
            note += " What speech to text often gets wrong in their voice, as heard and as meant: "
            note += corrections.map { "\"\($0.heard)\" means \"\($0.written)\"" }.joined(separator: "; ") + "."
        }
        guard note.count > limit else { return note }
        return String(note.prefix(limit - 1)) + "…"
    }

    /// The host's lists from its answer, or nil for an answer without them.
    static func parse(_ response: [String: Any]) -> (words: [String], corrections: [DictationCorrection])? {
        guard let host = parseHost(response) else { return nil }
        return (host.words, host.corrections)
    }

    /// The host's lists and identity from a GET or edits answer. `supportsEdits`
    /// requires both the top-level `edits: true` and a nonempty `hermes_id`, as
    /// the plugin only advertises the edits capability with an identity.
    static func parseHost(_ response: [String: Any]) -> DictationVocabularyHostState? {
        guard let vocabulary = response["vocabulary"] as? [String: Any] else { return nil }
        let words = (vocabulary["words"] as? [Any] ?? []).compactMap { $0 as? String }
        let corrections = (vocabulary["corrections"] as? [Any] ?? []).compactMap { item -> DictationCorrection? in
            guard let pair = item as? [String: Any], let heard = pair["heard"] as? String,
                  let written = pair["written"] as? String else { return nil }
            return DictationCorrection(heard: heard, written: written)
        }
        let hermesID = (response["hermes_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let edits = (response["edits"] as? Bool) == true && hermesID != nil
        return DictationVocabularyHostState(
            words: DictationCustomWords.canonicalized(words),
            corrections: DictationCorrections.canonicalized(corrections),
            hermesID: hermesID,
            supportsEdits: edits
        )
    }

    static func body(words: [String], corrections: [DictationCorrection]) -> [String: Any] {
        ["words": words, "corrections": corrections.map { ["heard": $0.heard, "written": $0.written] }]
    }

    /// The per-key operations turning `old` into `new`, ignoring case for
    /// matching. Only keys that differ are included, so an untouched local
    /// entry never replays over a remote delete or change. A word rewritten
    /// with different capitalization is removed then added.
    static func changes(
        from old: (words: [String], corrections: [DictationCorrection]),
        to new: (words: [String], corrections: [DictationCorrection])
    ) -> DictationVocabularyEdits {
        let oldWords = DictationCustomWords.canonicalized(old.words)
        let newWords = DictationCustomWords.canonicalized(new.words)
        let oldByKey = Dictionary(oldWords.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let newByKey = Dictionary(newWords.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        var removeWords: [String] = []
        for word in oldWords {
            guard let replacement = newByKey[word.lowercased()] else {
                removeWords.append(word)
                continue
            }
            if replacement != word { removeWords.append(word) }
        }
        var addWords: [String] = []
        for word in newWords {
            guard let previous = oldByKey[word.lowercased()] else {
                addWords.append(word)
                continue
            }
            if previous != word { addWords.append(word) }
        }

        let oldPairs = DictationCorrections.canonicalized(old.corrections)
        let newPairs = DictationCorrections.canonicalized(new.corrections)
        let oldPairsByKey = Dictionary(oldPairs.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let newPairsByKey = Dictionary(newPairs.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var removeCorrections: [String] = []
        var setKeys = Set<String>()
        for pair in oldPairs {
            guard let replacement = newPairsByKey[pair.id] else {
                removeCorrections.append(pair.heard)
                continue
            }
            if replacement != pair { setKeys.insert(pair.id) }
        }
        for pair in newPairs where oldPairsByKey[pair.id] == nil {
            setKeys.insert(pair.id)
        }
        let setCorrections = newPairs.filter { setKeys.contains($0.id) }
        return DictationVocabularyEdits(
            addWords: addWords,
            removeWords: removeWords,
            setCorrections: setCorrections,
            removeCorrections: removeCorrections
        )
    }

    /// `host` with `edits` applied as the plugin applies them: removes, then
    /// adds and sets (case-insensitive), so the newest accepted value wins.
    static func applying(
        _ edits: DictationVocabularyEdits,
        to host: (words: [String], corrections: [DictationCorrection])
    ) -> (words: [String], corrections: [DictationCorrection]) {
        let removeWordKeys = Set(edits.removeWords.map {
            DictationCustomWords.canonicalized($0).lowercased()
        }.filter { !$0.isEmpty })
        var words = DictationCustomWords.canonicalized(host.words).filter {
            !removeWordKeys.contains($0.lowercased())
        }
        for raw in edits.addWords {
            let word = DictationCustomWords.canonicalized(raw)
            guard !word.isEmpty else { continue }
            words.removeAll { $0.lowercased() == word.lowercased() }
            words.append(word)
        }
        let removedHeard = Set(edits.removeCorrections.map { $0.lowercased() })
        var corrections = DictationCorrections.canonicalized(host.corrections).filter {
            !removedHeard.contains($0.id)
        }
        for raw in edits.setCorrections {
            guard let pair = DictationCorrections.canonicalized(raw) else { continue }
            corrections.removeAll { $0.id == pair.id }
            corrections.append(pair)
        }
        // canonicalized keeps the first 100; trim first to keep appended offline additions.
        return (
            DictationCustomWords.canonicalized(Array(words.suffix(DictationCustomWords.maximumCount))),
            DictationCorrections.canonicalized(corrections)
        )
    }

    /// The device's lists with the host's: the host's first, then what
    /// only this device had (the host's spelling of a word kept, the host's
    /// correction for the same heard words kept). At the limit the host's
    /// oldest make room, so nothing added only here is lost.
    static func merged(
        host: (words: [String], corrections: [DictationCorrection]),
        device: (words: [String], corrections: [DictationCorrection])
    ) -> (words: [String], corrections: [DictationCorrection]) {
        let hostWords = DictationCustomWords.canonicalized(host.words)
        let hostSpelled = Set(hostWords.map { $0.lowercased() })
        let deviceOnly = DictationCustomWords.canonicalized(device.words).filter { !hostSpelled.contains($0.lowercased()) }
        let room = max(0, DictationCustomWords.maximumCount - deviceOnly.count)
        let words = DictationCustomWords.canonicalized(Array(hostWords.suffix(room)) + deviceOnly)
        let hostHeard = Set(host.corrections.map(\.id))
        // Newest last: the limit keeps the newest, this device's among them.
        let corrections = DictationCorrections.canonicalized(host.corrections + device.corrections.filter { !hostHeard.contains($0.id) })
        return (words, corrections)
    }
}

/// A sent message that started as a dictation, read against what the
/// dictation wrote: each short phrase the person typed over (a name, a
/// product code) is a correction they may want remembered. Nothing is
/// learned without their yes (issue 4858: learning comes only from the
/// person's own corrections).
enum DictationCorrectionLearner {
    /// The longest phrase either side of a correction, in words (each
    /// Chinese or Japanese character counts as one): enough for a product
    /// code read out ("zed d one one one three a").
    static let maximumWords = 6
    /// More separate changes than this is rewriting, not correcting.
    static let maximumCorrections = 3

    struct Token {
        var text: Substring
        var range: Range<String.Index>
    }

    /// Words, each Chinese or Japanese character on its own; punctuation
    /// and spaces left out, so a full stop added isn't a correction. A word
    /// keeps the hyphens, dots and underscores inside it ("ZD-111-3A").
    static func tokens(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if DictationWordChars.isUnspaced(character) {
                let next = text.index(after: index)
                tokens.append(Token(text: text[index..<next], range: index..<next))
                index = next
            } else if DictationWordChars.isWord(character) {
                var end = text.index(after: index)
                while end < text.endIndex {
                    let candidate = text[end]
                    if DictationWordChars.isSpaced(candidate) {
                        end = text.index(after: end)
                    } else if "-_.'’".contains(candidate),
                              text.index(after: end) < text.endIndex,
                              DictationWordChars.isSpaced(text[text.index(after: end)]) {
                        end = text.index(after: end)
                    } else {
                        break
                    }
                }
                tokens.append(Token(text: text[index..<end], range: index..<end))
                index = end
            } else {
                index = text.index(after: index)
            }
        }
        return tokens
    }

    /// The corrections `sent` makes to `dictated`, at most
    /// `maximumCorrections`, none the person already keeps. Empty when the
    /// message doesn't read as the dictation corrected: most of its words
    /// gone, or rewritten in more places than a correction would be.
    static func candidates(dictated: String, sent: String, known: [DictationCorrection] = DictationCorrections.load()) -> [DictationCorrection] {
        let heard = tokens(dictated)
        let typed = tokens(sent)
        guard !heard.isEmpty, !typed.isEmpty, heard.count <= 400, typed.count <= 800 else { return [] }
        // Longest common subsequence of the words, exact (case counts: "ZD" for "zt").
        let n = heard.count, m = typed.count
        var table = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i][j] = heard[i].text == typed[j].text ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        // Some of the dictation kept: otherwise it's another message, however
        // short.
        guard table[0][0] > 0 else { return [] }
        var hunks: [(heard: Range<Int>, typed: Range<Int>)] = []
        var i = 0, j = 0, hunkI = 0, hunkJ = 0
        func close() {
            if i > hunkI || j > hunkJ { hunks.append((hunkI..<i, hunkJ..<j)) }
        }
        while i < n || j < m {
            if i < n, j < m, heard[i].text == typed[j].text {
                close()
                i += 1; j += 1
                hunkI = i; hunkJ = j
            } else if j < m, i == n || table[i][j + 1] >= table[i + 1][j] {
                j += 1
            } else {
                i += 1
            }
        }
        close()
        // Words added or removed alone (more typed after the dictation, a
        // word dropped) aren't corrections; only words typed over are.
        let replaced = hunks.filter { !$0.heard.isEmpty && !$0.typed.isEmpty }
        guard replaced.count <= maximumCorrections, !replaced.isEmpty else { return [] }
        var found: [DictationCorrection] = []
        for hunk in replaced {
            guard hunk.heard.count <= maximumWords, hunk.typed.count <= maximumWords else { return [] }
            let heardText = String(dictated[heard[hunk.heard.lowerBound].range.lowerBound..<heard[hunk.heard.upperBound - 1].range.upperBound])
            let typedText = String(sent[typed[hunk.typed.lowerBound].range.lowerBound..<typed[hunk.typed.upperBound - 1].range.upperBound])
            guard let pair = DictationCorrections.canonicalized(DictationCorrection(heard: heardText, written: typedText)),
                  pair.heard.count <= DictationCustomWords.maximumLength,
                  pair.written.count <= DictationCustomWords.maximumLength,
                  !known.contains(pair), !found.contains(where: { $0.id == pair.id }),
                  !isCapitalizedOnly(pair) else { continue }
            found.append(pair)
        }
        return found
    }

    /// "the" made "The" at the start of a sentence: learning it would
    /// capitalize every "the".
    static func isCapitalizedOnly(_ pair: DictationCorrection) -> Bool {
        guard pair.heard.lowercased() == pair.written.lowercased() else { return false }
        return pair.heard.dropFirst() == pair.written.dropFirst()
    }
}

/// The person's list as this device has it, and the Hermes that keeps it.
@MainActor
final class DictationVocabularyStore: ObservableObject {
    static let shared = DictationVocabularyStore()

    @Published private(set) var words: [String]
    @Published private(set) var corrections: [DictationCorrection]
    /// The Hermes keeping the list: while there is one, a change goes there
    /// too, and Settings says it's shared.
    @Published private(set) var hostDashboardID: UUID?

    /// The identity of the Hermes whose list this device last took, prefixed
    /// by how it was known (`hermes:<id>` when the plugin reports one,
    /// `dashboard:<uuid>` for an older plugin).
    static let ownerKey = "conduit.dictation.vocabularyHost"
    /// The old whole-list unsent marker, kept only to quarantine a pending
    /// list written by the version before per-host deltas.
    static let unsentKey = "conduit.dictation.vocabularyUnsent"
    /// A Hermes' copy with unsent changes, kept aside by dashboard id. Old
    /// entries stay quarantined rather than being sent to an unverified host.
    static let stashKey = "conduit.dictation.vocabularyStash"
    /// Per-host baseline and desired lists, keyed by host identity. A pending
    /// delta is derived from these, so deletes and rewrites persist and
    /// repeated edits coalesce.
    ///
    /// Two kinds of copy here are kept for recovery by hand and never sent or
    /// removed by the app, since either may hold the only copy of an edit:
    /// - `quarantined:<uuid>` records: a dashboard-keyed record with unsent
    ///   changes, set aside when that dashboard first names its Hermes. One is
    ///   added per such upgrade (a plugin downgrade and upgrade again, with
    ///   edits between, adds another), so they stay few.
    /// - `<recordsKey>.unreadable`: the bytes of a value that didn't decode.
    ///   There is one, and a later unreadable value replaces it.
    static let recordsKey = "conduit.dictation.vocabularyHosts"

    private static let hermesPrefix = "hermes:"
    private static let dashboardPrefix = "dashboard:"

    private struct Stashed: Codable {
        var words: [String]
        var corrections: [DictationCorrection]
    }

    private struct HostRecord: Codable {
        var baselineWords: [String]
        var baselineCorrections: [DictationCorrection]
        var desiredWords: [String]
        var desiredCorrections: [DictationCorrection]
        var hermesID: String?
        var supportsEdits: Bool
        // A request can land even if we lose its answer. Keep the keys it
        // touched until an authoritative read or acknowledgement, including
        // an undo that happens to restore the original baseline.
        var uncertainWords: Set<String>?
        var uncertainHeard: Set<String>?

        var pending: DictationVocabularyEdits {
            var delta = DictationVocabulary.changes(
                from: (baselineWords, baselineCorrections), to: (desiredWords, desiredCorrections))
            let changed = Set((delta.addWords + delta.removeWords).map { $0.lowercased() })
            for key in (uncertainWords ?? []).subtracting(changed).sorted() {
                if let word = desiredWords.first(where: { $0.lowercased() == key }) { delta.addWords.append(word) }
                else { delta.removeWords.append(key) }
            }
            let changedPairs = Set(delta.setCorrections.map(\.id) + delta.removeCorrections.map { $0.lowercased() })
            for key in (uncertainHeard ?? []).subtracting(changedPairs).sorted() {
                if let pair = desiredCorrections.first(where: { $0.id == key }) { delta.setCorrections.append(pair) }
                else { delta.removeCorrections.append(key) }
            }
            return delta
        }

        // The device can only show 100 entries. A remote entry hidden to
        // make room for a pending addition was not deleted by this user.
        // Exclude it from the comparison, not from the server. A full host
        // can refuse the addition; the local edit then remains retryable.
        mutating func excludeHiddenEntries(removing edits: DictationVocabularyEdits) {
            guard supportsEdits else { return }
            let visible = Set((desiredWords + edits.removeWords).map { $0.lowercased() })
            baselineWords.removeAll { !visible.contains($0.lowercased()) }
            let heard = Set(desiredCorrections.map(\.id) + edits.removeCorrections.map { $0.lowercased() })
            baselineCorrections.removeAll { !heard.contains($0.id) }
        }
    }

    private let defaults: UserDefaults
    private var bridge: VoiceConfigurationRequesting?
    private var profile = "default"
    /// Changes with each connect: a write or read for an earlier Hermes is dropped.
    private var generation: UInt64 = 0
    /// Changes with each edit made here: a reply sent before the newest edit
    /// doesn't replace it (that edit's own write follows).
    private var edits: UInt64 = 0
    /// Writes go one at a time, in the order they were made.
    private var writes: Task<Void, Never>?
    /// Connects are serialized, so overlapping first connects merge the
    /// device's own list into one Hermes only.
    private var connects: Task<Void, Never>?
    /// Changes only on disconnect, cancelling connects still queued behind an
    /// earlier one without cancelling work already in flight for it.
    private var disconnectGeneration: UInt64 = 0
    /// The host record being built during a connect, so edits made while its
    /// read or write is in flight land in the same host's pending delta.
    private var editingHostKey: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        words = DictationCustomWords.load(defaults: defaults)
        corrections = DictationCorrections.load(defaults: defaults)
        migrateLegacyPendingIfNeeded()
        // Capture the last visible list before an offline edit, even on the
        // first launch after upgrading. Never infer deletions from an empty
        // baseline or send an unverified pre-upgrade snapshot.
        if let owner = ownerKeyValue() {
            var records = loadRecords()
            if records[owner] == nil {
                records[owner] = HostRecord(
                    baselineWords: words, baselineCorrections: corrections,
                    desiredWords: words, desiredCorrections: corrections,
                    hermesID: nil, supportsEdits: false)
                saveRecords(records)
            }
        }
    }

    var isShared: Bool { hostDashboardID != nil }

    /// Connected to a Hermes that keeps the list (or one that doesn't,
    /// `bridge` nil): reads its list into this device's. Until it has, the
    /// list isn't shared, so an edit made meanwhile stays here and merges
    /// in, never going to the Hermes before.
    func connect(bridge: VoiceConfigurationRequesting?, dashboardID: UUID?, profile: String, reportedID: String? = nil) async {
        let lifecycle = disconnectGeneration
        let previous = connects
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, lifecycle == self.disconnectGeneration else { return }
            await self.writes?.value
            guard lifecycle == self.disconnectGeneration else { return }
            self.generation &+= 1
            let current = self.generation
            await self.performConnect(
                bridge: bridge, dashboardID: dashboardID, profile: profile, reportedID: reportedID, generation: current)
        }
        connects = task
        await task.value
    }

    private func performConnect(
        bridge: VoiceConfigurationRequesting?,
        dashboardID: UUID?,
        profile: String,
        reportedID: String?,
        generation current: UInt64
    ) async {
        persistActiveDesired()
        self.bridge = nil
        hostDashboardID = nil
        guard let bridge, let dashboardID else { return }
        let path = DashboardPath.withProfile(DictationVocabulary.path, profile: profile)
        let beforeRead = (words: words, corrections: corrections)
        let answer: [String: Any]
        do {
            answer = try await bridge.requestJSON(path: path, method: "GET", body: nil)
        } catch {
            guard current == generation else { return }
            vocabularyLog.notice("Dictation words not read: \(LogRedaction.describing(error), privacy: .public)")
            return
        }
        guard current == generation, let host = DictationVocabulary.parseHost(answer) else { return }
        let previousOwner = ownerKeyValue()
        let hostKey: String
        // Older vocabulary endpoints lack identity, but their current
        // capability report can already bind edits across a plugin upgrade.
        if let reportedID, let id = host.hermesID, id != reportedID {
            // Two answers from one dashboard naming two installs: neither is
            // trusted with this device's words. No id goes in the log.
            vocabularyLog.notice("Dictation words not shared: the list's Hermes isn't the one the plugin report named")
            return
        }
        if let hermesID = host.hermesID ?? reportedID, !hermesID.isEmpty {
            hostKey = Self.hermesPrefix + dashboardID.uuidString + ":" + hermesID
        } else {
            hostKey = Self.dashboardPrefix + dashboardID.uuidString
        }
        var records = loadRecords()
        let legacyKey = Self.dashboardPrefix + dashboardID.uuidString
        if hostKey != legacyKey, let legacy = records.removeValue(forKey: legacyKey), !legacy.pending.isEmpty {
            // Never resume unverified pending writes after a downgrade: an
            // older correction could overwrite a newer acknowledged one.
            records["quarantined:" + UUID().uuidString] = legacy
        }
        var record: HostRecord
        let hostLists = (words: host.words, corrections: host.corrections)
        if let stored = records[hostKey] {
            // Same Hermes reached again: rebase this host's pending delta onto
            // the list it answers with now, so remote deletes and changes of
            // untouched keys are kept and our changed keys still win.
            record = stored
            let pending = stored.pending
            record.uncertainWords = nil
            record.uncertainHeard = nil
            let rebased = DictationVocabulary.applying(pending, to: hostLists)
            record.baselineWords = host.words
            record.baselineCorrections = host.corrections
            record.desiredWords = rebased.words
            record.desiredCorrections = rebased.corrections
            record.hermesID = host.hermesID
            record.supportsEdits = host.supportsEdits
            record.excludeHiddenEntries(removing: pending)
        } else {
            let merged: (words: [String], corrections: [DictationCorrection])
            let duringRead = DictationVocabulary.changes(from: beforeRead, to: (words, corrections))
            if previousOwner == nil {
                // This device's own list merges into the first Hermes that
                // keeps one; the host wins initial unedited collisions.
                let initial = DictationVocabulary.merged(host: hostLists, device: beforeRead)
                merged = DictationVocabulary.applying(duringRead, to: initial)
            } else {
                // Another Hermes' copy, or a quarantined legacy pending list:
                // never merged into this one.
                merged = hostLists
            }
            record = HostRecord(
                baselineWords: host.words,
                baselineCorrections: host.corrections,
                desiredWords: merged.words,
                desiredCorrections: merged.corrections,
                hermesID: host.hermesID,
                supportsEdits: host.supportsEdits
            )
            record.excludeHiddenEntries(removing: duringRead)
        }
        records[hostKey] = record
        saveRecords(records)
        // Claim ownership before the first write: disconnect may invalidate its
        // answer after the host has already accepted the device list.
        defaults.set(hostKey, forKey: Self.ownerKey)
        editingHostKey = hostKey
        defer {
            if editingHostKey == hostKey { editingHostKey = nil }
        }
        keepLocally(record.desiredWords, record.desiredCorrections)

        var rounds = 0
        while true {
            let editsBefore = edits
            records = loadRecords()
            guard let currentRecord = records[hostKey] else { break }
            let desired = (words: currentRecord.desiredWords, corrections: currentRecord.desiredCorrections)
            let delta = currentRecord.pending
            if !delta.isEmpty {
                do {
                    if host.supportsEdits, let hermesID = host.hermesID {
                        let editsPath = DashboardPath.withProfile(DictationVocabulary.editsPath, profile: profile)
                        markSent(delta, for: hostKey)
                        let saved = try await bridge.requestJSON(
                            path: editsPath, method: "POST", body: delta.body(hermesID: hermesID))
                        guard current == generation else { return }
                        guard let response = DictationVocabulary.parseHost(saved),
                              response.hermesID == hermesID, response.supportsEdits else {
                            throw URLError(.cannotParseResponse)
                        }
                        applyWriteAnswer(response, key: hostKey, sentDesired: desired, current: current)
                    } else {
                        let fresh: DictationVocabularyHostState
                        if rounds == 0 {
                            fresh = host
                        } else {
                            let read = try await bridge.requestJSON(path: path, method: "GET", body: nil)
                            guard current == generation else { return }
                            guard let latestHost = DictationVocabulary.parseHost(read),
                                  !latestHost.supportsEdits,
                                  latestHost.hermesID == host.hermesID else {
                                throw URLError(.cannotParseResponse)
                            }
                            fresh = latestHost
                        }
                        guard current == generation else { return }
                        records = loadRecords()
                        guard let latestRecord = records[hostKey] else { break }
                        let latestDelta = latestRecord.pending
                        let rebased = DictationVocabulary.applying(
                            latestDelta, to: (fresh.words, fresh.corrections))
                        markSent(latestDelta, for: hostKey)
                        let saved = try await bridge.requestJSON(
                            path: path, method: "PUT",
                            body: DictationVocabulary.body(words: rebased.words, corrections: rebased.corrections))
                        guard current == generation else { return }
                        guard let response = DictationVocabulary.parseHost(saved),
                              !response.supportsEdits,
                              response.hermesID == host.hermesID else {
                            throw URLError(.cannotParseResponse)
                        }
                        applyWriteAnswer(response, key: hostKey, sentDesired: (latestRecord.desiredWords, latestRecord.desiredCorrections), current: current)
                    }
                } catch {
                    guard current == generation else { return }
                    vocabularyLog.notice("Dictation words not merged: \(LogRedaction.describing(error), privacy: .public)")
                }
            }
            if edits == editsBefore { break }
            rounds += 1
            if rounds >= 3 {
                vocabularyLog.notice("Dictation words not merged: still being edited after 3 rounds")
                break
            }
        }
        guard current == generation else { return }
        records = loadRecords()
        if let final = records[hostKey] {
            keepLocally(final.desiredWords, final.desiredCorrections)
        }
        defaults.removeObject(forKey: Self.unsentKey)
        self.bridge = bridge
        self.profile = profile
        hostDashboardID = dashboardID
    }

    private func ownerKeyValue() -> String? {
        guard let raw = defaults.string(forKey: Self.ownerKey) else { return nil }
        if raw.hasPrefix(Self.hermesPrefix) || raw.hasPrefix(Self.dashboardPrefix) { return raw }
        return Self.dashboardPrefix + raw
    }

    /// Before per-host records, an unsent list was keyed by dashboard id with
    /// no Hermes identity. Keep it quarantined rather than guessing which
    /// Hermes the dashboard now points at.
    private func migrateLegacyPendingIfNeeded() {
        _ = stashed()
        guard let raw = defaults.string(forKey: Self.ownerKey),
              !raw.hasPrefix(Self.hermesPrefix), !raw.hasPrefix(Self.dashboardPrefix) else { return }
        if defaults.bool(forKey: Self.unsentKey) {
            var kept = stashed()
            let quarantineKey = Self.dashboardPrefix + raw
            if kept[quarantineKey] == nil {
                kept[quarantineKey] = Stashed(words: words, corrections: corrections)
                saveStash(kept)
            }
        }
        defaults.set(Self.dashboardPrefix + raw, forKey: Self.ownerKey)
        defaults.removeObject(forKey: Self.unsentKey)
    }

    private func persistActiveDesired() {
        guard editingHostKey == nil, let key = ownerKeyValue() else { return }
        persistDesired(key: key, words: words, corrections: corrections)
    }

    private func persistDesired(key: String, words: [String], corrections: [DictationCorrection]) {
        var records = loadRecords()
        guard var record = records[key] else { return }
        guard record.desiredWords != words || record.desiredCorrections != corrections else { return }
        record.desiredWords = words
        record.desiredCorrections = corrections
        records[key] = record
        saveRecords(records)
    }

    private func markSent(_ edits: DictationVocabularyEdits, for key: String) {
        var records = loadRecords()
        records[key]?.uncertainWords = Set((edits.addWords + edits.removeWords).map { $0.lowercased() })
        records[key]?.uncertainHeard = Set(edits.setCorrections.map(\.id) + edits.removeCorrections.map { $0.lowercased() })
        saveRecords(records)
    }

    private func loadRecords() -> [String: HostRecord] {
        guard let data = defaults.data(forKey: Self.recordsKey) else { return [:] }
        guard let records = try? JSONDecoder().decode([String: HostRecord].self, from: data) else {
            defaults.set(data, forKey: Self.recordsKey + ".unreadable")
            vocabularyLog.notice("Dictation records unreadable; original copy kept aside")
            return [:]
        }
        return records
    }

    private func saveRecords(_ records: [String: HostRecord]) {
        if records.isEmpty {
            defaults.removeObject(forKey: Self.recordsKey)
        } else if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Self.recordsKey)
        }
    }

    /// Legacy stashed lists (from before per-host deltas) stay quarantined;
    /// a corrupt stash is logged and ignored rather than blocking a connect.
    private func stashed() -> [String: Stashed] {
        guard let data = defaults.data(forKey: Self.stashKey) else { return [:] }
        guard let kept = try? JSONDecoder().decode([String: Stashed].self, from: data) else {
            vocabularyLog.notice("Dictation words kept for other Hermes unreadable; dropped")
            return [:]
        }
        return kept
    }

    private func saveStash(_ kept: [String: Stashed]) {
        if kept.isEmpty {
            defaults.removeObject(forKey: Self.stashKey)
        } else if let data = try? JSONEncoder().encode(kept) {
            defaults.set(data, forKey: Self.stashKey)
        }
    }

    /// Once the writes made so far have their answers (tests).
    func settled() async {
        await writes?.value
    }

    /// Signed out, or the Hermes went away: the list here stays its copy for
    /// dictating offline, and a change made meanwhile goes to it next time.
    func disconnect() {
        disconnectGeneration &+= 1
        generation &+= 1
        persistActiveDesired()
        bridge = nil
        hostDashboardID = nil
        editingHostKey = nil
    }

    /// Settings' lists, here at once and sent as this host's pending delta.
    func save(words: [String], corrections: [DictationCorrection]) {
        keepLocally(words, corrections)
        enqueueWrite(learn: nil, failure: "Dictation words not saved")
    }

    /// A correction the person said yes to. On the Hermes it's added to
    /// whatever its list holds by then, so another device's change stays.
    func learn(_ pair: DictationCorrection) {
        guard let pair = DictationCorrections.canonicalized(pair) else { return }
        let hadPending: Bool
        if let key = ownerKeyValue(), let record = loadRecords()[key] {
            hadPending = !record.pending.isEmpty
        } else {
            hadPending = false
        }
        keepLocally(words, corrections + [pair])
        enqueueWrite(learn: hadPending ? nil : pair, failure: "Correction not saved")
    }

    private func enqueueWrite(learn: DictationCorrection?, failure: String) {
        edits &+= 1
        guard bridge != nil, isShared else { return }
        let (profile, current, previous) = (self.profile, generation, writes)
        writes = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, current == self.generation else { return }
            guard let bridge = self.bridge, self.isShared, let key = self.ownerKeyValue() else { return }
            await self.writePending(
                key: key, bridge: bridge, profile: profile, learn: learn, failure: failure, current: current)
        }
    }

    private func writePending(
        key: String,
        bridge: VoiceConfigurationRequesting,
        profile: String,
        learn: DictationCorrection?,
        failure: String,
        current: UInt64
    ) async {
        var records = loadRecords()
        guard let record = records[key] else { return }
        let desired = (words: record.desiredWords, corrections: record.desiredCorrections)
        let delta = record.pending
        guard !delta.isEmpty else { return }
        do {
            if record.supportsEdits, let hermesID = record.hermesID {
                let path = DashboardPath.withProfile(DictationVocabulary.editsPath, profile: profile)
                markSent(delta, for: key)
                let saved = try await bridge.requestJSON(
                    path: path, method: "POST", body: delta.body(hermesID: hermesID))
                guard current == generation else { return }
                guard let answer = DictationVocabulary.parseHost(saved),
                      answer.hermesID == hermesID, answer.supportsEdits else {
                    throw URLError(.cannotParseResponse)
                }
                applyWriteAnswer(answer, key: key, sentDesired: desired, current: current)
                return
            }
            let readPath = DashboardPath.withProfile(DictationVocabulary.path, profile: profile)
            if let learn, isOnlyLearnedCorrection(delta, pair: learn), record.hermesID == nil {
                let path = DashboardPath.withProfile(DictationVocabulary.learnPath, profile: profile)
                markSent(delta, for: key)
                let saved = try await bridge.requestJSON(
                    path: path, method: "POST",
                    body: ["heard": learn.heard, "written": learn.written])
                guard current == generation else { return }
                guard let answer = DictationVocabulary.parseHost(saved), answer.hermesID == nil else {
                    throw URLError(.cannotParseResponse)
                }
                applyWriteAnswer(answer, key: key, sentDesired: desired, current: current)
                return
            }
            // Legacy servers replace the whole list. Read a fresh copy first
            // and rebase only our pending delta before PUT, so another
            // device's changes stay. Never send identified pending edits to an
            // unverified legacy host.
            let freshAnswer = try await bridge.requestJSON(path: readPath, method: "GET", body: nil)
            guard current == generation else { return }
            guard let fresh = DictationVocabulary.parseHost(freshAnswer), !fresh.supportsEdits else {
                throw URLError(.cannotParseResponse)
            }
            if let expectedID = record.hermesID {
                guard fresh.hermesID == expectedID else { throw URLError(.cannotParseResponse) }
            } else {
                guard fresh.hermesID == nil else { throw URLError(.cannotParseResponse) }
            }
            records = loadRecords()
            guard let latest = records[key] else { return }
            let latestDelta = latest.pending
            guard !latestDelta.isEmpty else { return }
            let rebased = DictationVocabulary.applying(
                latestDelta, to: (fresh.words, fresh.corrections))
            markSent(latestDelta, for: key)
            let saved = try await bridge.requestJSON(
                path: readPath, method: "PUT",
                body: DictationVocabulary.body(words: rebased.words, corrections: rebased.corrections))
            guard current == generation else { return }
            guard let answer = DictationVocabulary.parseHost(saved), !answer.supportsEdits else {
                throw URLError(.cannotParseResponse)
            }
            if let expectedID = latest.hermesID {
                guard answer.hermesID == expectedID else { throw URLError(.cannotParseResponse) }
            } else {
                guard answer.hermesID == nil else { throw URLError(.cannotParseResponse) }
            }
            applyWriteAnswer(answer, key: key, sentDesired: (latest.desiredWords, latest.desiredCorrections), current: current)
        } catch {
            guard current == generation else { return }
            vocabularyLog.notice("\(failure, privacy: .public): \(LogRedaction.describing(error), privacy: .public)")
        }
    }

    private func isOnlyLearnedCorrection(_ edits: DictationVocabularyEdits, pair: DictationCorrection) -> Bool {
        edits.addWords.isEmpty && edits.removeWords.isEmpty && edits.removeCorrections.isEmpty &&
            edits.setCorrections == [pair]
    }

    private func applyWriteAnswer(
        _ answer: DictationVocabularyHostState,
        key: String,
        sentDesired: (words: [String], corrections: [DictationCorrection]),
        current: UInt64
    ) {
        var records = loadRecords()
        guard var record = records[key] else { return }
        let newer = DictationVocabulary.changes(
            from: sentDesired,
            to: (record.desiredWords, record.desiredCorrections))
        let merged = DictationVocabulary.applying(newer, to: (answer.words, answer.corrections))
        record.uncertainWords = nil
        record.uncertainHeard = nil
        record.baselineWords = answer.words
        record.baselineCorrections = answer.corrections
        record.desiredWords = merged.words
        record.desiredCorrections = merged.corrections
        if let hermesID = answer.hermesID { record.hermesID = hermesID }
        record.supportsEdits = answer.supportsEdits
        record.excludeHiddenEntries(removing: newer)
        records[key] = record
        saveRecords(records)
        guard current == generation, key == ownerKeyValue() else { return }
        keepLocally(merged.words, merged.corrections)
    }

    private func keepLocally(_ words: [String], _ corrections: [DictationCorrection]) {
        DictationCustomWords.save(words, defaults: defaults)
        DictationCorrections.save(corrections, defaults: defaults)
        let words = DictationCustomWords.load(defaults: defaults)
        let corrections = DictationCorrections.load(defaults: defaults)
        if words != self.words { self.words = words }
        if corrections != self.corrections { self.corrections = corrections }
        if let key = editingHostKey ?? ownerKeyValue() {
            persistDesired(key: key, words: words, corrections: corrections)
        }
    }
}
