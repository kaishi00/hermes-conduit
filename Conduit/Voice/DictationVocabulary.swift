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

enum DictationVocabulary {
    static let capability = "dictation-vocabulary"
    static let path = "/api/plugins/conduit_push/dictation/vocabulary"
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
        guard let vocabulary = response["vocabulary"] as? [String: Any] else { return nil }
        let words = (vocabulary["words"] as? [Any] ?? []).compactMap { $0 as? String }
        let corrections = (vocabulary["corrections"] as? [Any] ?? []).compactMap { item -> DictationCorrection? in
            guard let pair = item as? [String: Any], let heard = pair["heard"] as? String,
                  let written = pair["written"] as? String else { return nil }
            return DictationCorrection(heard: heard, written: written)
        }
        return (DictationCustomWords.canonicalized(words), DictationCorrections.canonicalized(corrections))
    }

    static func body(words: [String], corrections: [DictationCorrection]) -> [String: Any] {
        ["words": words, "corrections": corrections.map { ["heard": $0.heard, "written": $0.written] }]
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

    /// The dashboard whose Hermes this device's list came from. Absent, the
    /// list is this device's own (words from before Hermes kept them): it
    /// merges into the next Hermes that keeps one. Present, the list is that
    /// Hermes' copy and never merges into another's (one list per Hermes).
    static let ownerKey = "conduit.dictation.vocabularyHost"
    /// The list here has a change no Hermes took (made offline, or a write
    /// that failed): its own Hermes merges it in when it's reached again.
    static let unsentKey = "conduit.dictation.vocabularyUnsent"
    /// A Hermes' copy with unsent changes, by dashboard, kept when another
    /// Hermes' list took its place here.
    static let stashKey = "conduit.dictation.vocabularyStash"

    private struct Stashed: Codable {
        var words: [String]
        var corrections: [DictationCorrection]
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
    /// A write to the Hermes connected failed since its list was last taken.
    private var writeFailed = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        words = DictationCustomWords.load(defaults: defaults)
        corrections = DictationCorrections.load(defaults: defaults)
    }

    var isShared: Bool { hostDashboardID != nil }

    /// Connected to a Hermes that keeps the list (or one that doesn't,
    /// `bridge` nil): reads its list into this device's. Until it has, the
    /// list isn't shared, so an edit made meanwhile stays here and merges
    /// in, never going to the Hermes before.
    func connect(bridge: VoiceConfigurationRequesting?, dashboardID: UUID?, profile: String) async {
        generation &+= 1
        let current = generation
        self.bridge = nil
        hostDashboardID = nil
        guard let bridge, let dashboardID else { return }
        let path = DashboardPath.withProfile(DictationVocabulary.path, profile: profile)
        let answer: [String: Any]
        do {
            answer = try await bridge.requestJSON(path: path, method: "GET", body: nil)
        } catch {
            vocabularyLog.notice("Dictation words not read: \(LogRedaction.describing(error), privacy: .public)")
            return
        }
        guard current == generation, var acknowledged = DictationVocabulary.parse(answer) else { return }
        let key = dashboardID.uuidString
        stashOutgoing(for: key)
        // What this Hermes hasn't seen goes to it before the list counts as
        // shared, an edit made here while that was on its way included.
        var rounds = 0
        var kept = acknowledged
        var mergeFailed = false
        while true {
            let editsBefore = edits
            // Each round merges into the list the Hermes last answered with,
            // never a merge it refused, so a newer edit here wins over it.
            var merged = acknowledged
            for addition in additions(for: key) {
                merged = DictationVocabulary.merged(host: merged, device: addition)
            }
            kept = merged
            mergeFailed = false
            if merged.words != acknowledged.words || merged.corrections != acknowledged.corrections {
                do {
                    let saved = try await bridge.requestJSON(
                        path: path, method: "PUT",
                        body: DictationVocabulary.body(words: merged.words, corrections: merged.corrections))
                    guard current == generation else { return }
                    acknowledged = DictationVocabulary.parse(saved) ?? merged
                    kept = acknowledged
                } catch {
                    // The Hermes' list is read, so it's shared, the merged list
                    // kept here as a change it hasn't taken yet: the next save
                    // or connect sends it. An edit made while it was on its way
                    // merges in below, like after a write that was taken.
                    guard current == generation else { return }
                    vocabularyLog.notice("Dictation words not merged: \(LogRedaction.describing(error), privacy: .public)")
                    mergeFailed = true
                }
            }
            if edits == editsBefore { break }
            rounds += 1
            guard rounds < 3 else {
                vocabularyLog.notice("Dictation words not merged: still being edited after 3 rounds")
                return
            }
        }
        // An edit to the outgoing list made while the merge was on its way.
        stashOutgoing(for: key)
        keepLocally(kept.words, kept.corrections)
        defaults.set(key, forKey: Self.ownerKey)
        if mergeFailed {
            defaults.set(true, forKey: Self.unsentKey)
        } else {
            defaults.removeObject(forKey: Self.unsentKey)
        }
        writeFailed = mergeFailed
        stash(nil, nil, for: key)
        self.bridge = bridge
        self.profile = profile
        hostDashboardID = dashboardID
    }

    /// Another Hermes' copy with changes it hasn't taken waits for it, before
    /// the list of dashboard `key` takes its place here.
    private func stashOutgoing(for key: String) {
        guard let owner = defaults.string(forKey: Self.ownerKey), owner != key,
              defaults.bool(forKey: Self.unsentKey) else { return }
        stash(words, corrections, for: owner)
        defaults.removeObject(forKey: Self.unsentKey)
    }

    /// What the Hermes on dashboard `key` merges in: this device's own list,
    /// or its copy here with changes it didn't take, and its copy kept aside.
    private func additions(for key: String) -> [(words: [String], corrections: [DictationCorrection])] {
        var result: [(words: [String], corrections: [DictationCorrection])] = []
        let owner = defaults.string(forKey: Self.ownerKey)
        if owner == nil || (owner == key && defaults.bool(forKey: Self.unsentKey)) {
            result.append((words, corrections))
        }
        if let kept = stashed()[key] { result.append((kept.words, kept.corrections)) }
        return result
    }

    private func stashed() -> [String: Stashed] {
        guard let data = defaults.data(forKey: Self.stashKey) else { return [:] }
        guard let kept = try? JSONDecoder().decode([String: Stashed].self, from: data) else {
            vocabularyLog.notice("Dictation words kept for other Hermes unreadable; dropped")
            return [:]
        }
        return kept
    }

    private func stash(_ words: [String]?, _ corrections: [DictationCorrection]?, for key: String) {
        var kept = stashed()
        if let words, let corrections {
            kept[key] = Stashed(words: words, corrections: corrections)
        } else {
            guard kept.removeValue(forKey: key) != nil else { return }
        }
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
        generation &+= 1
        bridge = nil
        hostDashboardID = nil
    }

    /// Settings' lists, here at once and on the Hermes keeping them.
    func save(words: [String], corrections: [DictationCorrection]) {
        keepLocally(words, corrections)
        let body = DictationVocabulary.body(words: self.words, corrections: self.corrections)
        send(DictationVocabulary.path, method: "PUT", body: body, failure: "Dictation words not saved")
    }

    /// A correction the person said yes to. On the Hermes it's added to
    /// whatever its list holds by then, so another device's change stays.
    func learn(_ pair: DictationCorrection) {
        guard let pair = DictationCorrections.canonicalized(pair) else { return }
        keepLocally(words, corrections + [pair])
        send(DictationVocabulary.learnPath, method: "POST", body: ["heard": pair.heard, "written": pair.written], failure: "Correction not saved")
    }

    /// An edit made here, sent to the Hermes keeping the list after the
    /// writes before it. Its reply becomes this device's list unless a newer
    /// edit was made meanwhile or another Hermes connected.
    private func send(_ path: String, method: String, body: [String: Any], failure: String) {
        edits &+= 1
        guard let bridge, isShared else {
            // No Hermes has this edit: the list's own Hermes merges it in.
            defaults.set(true, forKey: Self.unsentKey)
            return
        }
        // Unsent until its Hermes answers, so a switch meanwhile keeps it aside.
        defaults.set(true, forKey: Self.unsentKey)
        let (profile, current, edit, previous) = (self.profile, generation, edits, writes)
        writes = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            // Another connect first: the change waits for its Hermes, here or
            // kept aside.
            guard current == self.generation else { return }
            // A correction learned sends that pair alone: after a change that
            // failed, it stays unsent, and the list here keeps it.
            let partial = method != "PUT" && self.writeFailed
            do {
                let saved = try await bridge.requestJSON(
                    path: DashboardPath.withProfile(path, profile: profile), method: method, body: body)
                guard current == self.generation, edit == self.edits, !partial else { return }
                // Taken, and no newer edit is on its way.
                self.writeFailed = false
                self.defaults.removeObject(forKey: Self.unsentKey)
                if let host = DictationVocabulary.parse(saved) { self.keepLocally(host.words, host.corrections) }
            } catch {
                // The Hermes didn't take it: still unsent, it merges in next time.
                if current == self.generation { self.writeFailed = true }
                vocabularyLog.notice("\(failure, privacy: .public): \(LogRedaction.describing(error), privacy: .public)")
            }
        }
    }

    private func keepLocally(_ words: [String], _ corrections: [DictationCorrection]) {
        DictationCustomWords.save(words, defaults: defaults)
        DictationCorrections.save(corrections, defaults: defaults)
        let words = DictationCustomWords.load(defaults: defaults)
        let corrections = DictationCorrections.load(defaults: defaults)
        if words != self.words { self.words = words }
        if corrections != self.corrections { self.corrections = corrections }
    }
}
