//
//  DictationVocabularyTests.swift
//  ConduitTests
//
//  Dictation corrections, the hints and live-call note made from the
//  person's words, and corrections learned from their edits (issue 4858).
//  An extension of an existing class, so CI plans no new test class.
//

import XCTest
@testable import Conduit

extension ComposerFullEditorTests {
    private func pair(_ heard: String, _ written: String) -> DictationCorrection {
        DictationCorrection(heard: heard, written: written)
    }

    func testCorrectionsReplaceWholeWordsIgnoringCase() {
        let corrections = [pair("zt one one one three a", "ZD-111-3A"), pair("milan", "Milim"), pair("con", "Conduit")]
        XCTAssertEqual(
            DictationCorrections.apply("Order zt one one one three a for Milan.", corrections: corrections),
            "Order ZD-111-3A for Milim."
        )
        XCTAssertEqual(
            DictationCorrections.apply("The content is fine", corrections: corrections),
            "The content is fine",
            "a heard word inside another word is left alone"
        )
        XCTAssertEqual(DictationCorrections.apply("con, then con", corrections: corrections), "Conduit, then Conduit")
        XCTAssertEqual(DictationCorrections.apply("", corrections: corrections), "")
    }

    func testCorrectionsTakeTheLongestMatchFirst() {
        let corrections = [pair("hermes", "Hermes"), pair("hermes agent", "Hermes Agent")]
        XCTAssertEqual(
            DictationCorrections.apply("ask hermes agent and hermes", corrections: corrections),
            "ask Hermes Agent and Hermes"
        )
    }

    func testCorrectionsMatchInsideUnspacedScripts() {
        XCTAssertEqual(
            DictationCorrections.apply("我在用康杜特写代码", corrections: [pair("康杜特", "Conduit")]),
            "我在用Conduit写代码"
        )
    }

    func testCorrectionsKeepTheNewestForTheSameHeardWords() {
        let kept = DictationCorrections.canonicalized([
            pair(" milan ", "Milan"), pair("Milan", "Milim"), pair("x", "x"), pair("", "y"), pair("MILAN", "Milim 2"),
        ])
        XCTAssertEqual(kept, [pair("MILAN", "Milim 2")])
        let many = (0..<150).map { pair("heard \($0)", "written \($0)") }
        let trimmed = DictationCorrections.canonicalized(many)
        XCTAssertEqual(trimmed.count, DictationCorrections.maximumCount)
        XCTAssertEqual(trimmed.last, pair("heard 149", "written 149"), "the newest are kept")
    }

    func testCorrectionsRoundTripThroughDefaults() throws {
        let suite = "DictationVocabularyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(DictationCorrections.load(defaults: defaults), [])
        DictationCorrections.save([pair("milan", "Milim")], defaults: defaults)
        XCTAssertEqual(DictationCorrections.load(defaults: defaults), [pair("milan", "Milim")])
        DictationCorrections.save([], defaults: defaults)
        XCTAssertNil(defaults.object(forKey: DictationCorrections.preferenceKey))
    }

    func testHintsAndLiveCallNoteCarryWordsAndCorrections() {
        XCTAssertEqual(
            DictationVocabulary.hints(words: ["Conduit", "Milim"], corrections: [pair("milan", "Milim"), pair("zt", "ZD-111")]),
            ["Conduit", "Milim", "ZD-111"]
        )
        XCTAssertEqual(DictationVocabulary.liveCallNote(words: [], corrections: []), "")
        let note = DictationVocabulary.liveCallNote(words: ["Conduit"], corrections: [pair("milan", "Milim")])
        XCTAssertTrue(note.contains("\"Conduit\", \"Milim\""), note)
        XCTAssertTrue(note.contains("\"milan\" means \"Milim\""), note)
        let long = DictationVocabulary.liveCallNote(words: (0..<100).map { "Word number \($0)" }, corrections: [], limit: 300)
        XCTAssertEqual(long.count, 300)
        XCTAssertTrue(long.hasSuffix("…"))
    }

    func testHostListParsesAndMergesWithTheDevicesList() {
        let answer: [String: Any] = ["vocabulary": [
            "words": ["Conduit", "conduit", 3],
            "corrections": [["heard": "milan", "written": "Milim"], ["heard": "bad"]],
        ]]
        let host = try? XCTUnwrap(DictationVocabulary.parse(answer))
        XCTAssertEqual(host?.words, ["Conduit"])
        XCTAssertEqual(host?.corrections, [pair("milan", "Milim")])
        XCTAssertNil(DictationVocabulary.parse(["ok": true]))

        let merged = DictationVocabulary.merged(
            host: (["Conduit"], [pair("milan", "Milim")]),
            device: (["conduit", "Hermes"], [pair("Milan", "Milan Kundera"), pair("zt", "ZD")])
        )
        XCTAssertEqual(merged.words, ["Conduit", "Hermes"])
        XCTAssertEqual(merged.corrections, [pair("milan", "Milim"), pair("zt", "ZD")], "the host's correction wins")
    }

    func testMergingIntoFullListsKeepsWhatOnlyThisDeviceHad() {
        let hostWords = (0..<100).map { "word\($0)" }
        let hostPairs = (0..<100).map { pair("heard\($0)", "written\($0)") }
        let merged = DictationVocabulary.merged(
            host: (hostWords, hostPairs),
            device: (["word5", "Offline"], [pair("heard5", "other"), pair("zt", "ZD")])
        )
        XCTAssertEqual(merged.words.count, 100)
        XCTAssertEqual(merged.words.last, "Offline", "the device's word is kept")
        XCTAssertFalse(merged.words.contains("word0"), "the host's oldest made room")
        XCTAssertTrue(merged.words.contains("word5"))
        XCTAssertEqual(merged.corrections.count, 100)
        XCTAssertEqual(merged.corrections.last, pair("zt", "ZD"), "the device's correction is kept")
        XCTAssertTrue(merged.corrections.contains(pair("heard5", "written5")), "the host's correction wins")
        XCTAssertFalse(merged.corrections.contains(pair("heard0", "written0")))
    }

    func testLearnerFindsWordsTypedOver() {
        XCTAssertEqual(
            DictationCorrectionLearner.candidates(
                dictated: "Please order zt one one one three a for Milan today",
                sent: "Please order ZD-111-3A for Milim today.",
                known: []
            ),
            [pair("zt one one one three a", "ZD-111-3A"), pair("Milan", "Milim")]
        )
    }

    func testLearnerOffersShortReplacementsOnly() {
        XCTAssertEqual(
            DictationCorrectionLearner.candidates(dictated: "send it to Milan tomorrow", sent: "send it to Milim tomorrow", known: []),
            [pair("Milan", "Milim")]
        )
        XCTAssertEqual(
            DictationCorrectionLearner.candidates(dictated: "send it to Milan", sent: "send it to Milan, then call me back", known: []),
            [],
            "words added after the dictation aren't corrections"
        )
        XCTAssertEqual(
            DictationCorrectionLearner.candidates(dictated: "the weather is nice", sent: "The weather is nice.", known: []),
            [],
            "capitalizing a sentence's first word isn't learned"
        )
        XCTAssertEqual(
            DictationCorrectionLearner.candidates(dictated: "send it to Milan", sent: "send it to Milim", known: [pair("Milan", "Milim")]),
            [],
            "a correction already kept isn't offered again"
        )
        XCTAssertEqual(
            DictationCorrectionLearner.candidates(
                dictated: "one two three four five six seven eight",
                sent: "completely different words written over the whole thing instead",
                known: []
            ),
            [],
            "a rewritten message is another message"
        )
        XCTAssertEqual(
            DictationCorrectionLearner.candidates(dictated: "hello there", sent: "hi friend", known: []),
            [],
            "a short message rewritten is another message too"
        )
        XCTAssertEqual(
            DictationCorrectionLearner.candidates(dictated: "a b c d e f g h", sent: "x b y d z f w h", known: []),
            [],
            "more than three changes is rewriting"
        )
    }

    /// The draft as dictation left it, typed words before it included: only
    /// the words typed over are offered (Greptile on #4867).
    func testLearnerReadsTheWholeDraftAsDictationLeftIt() {
        XCTAssertEqual(
            DictationCorrectionLearner.candidates(dictated: "Please contact Milan", sent: "Please contact Milim", known: []),
            [pair("Milan", "Milim")]
        )
    }

    func testLearnerReadsUnspacedScriptsCharacterByCharacter() {
        XCTAssertEqual(
            DictationCorrectionLearner.candidates(dictated: "我在用康杜特写代码", sent: "我在用Conduit写代码", known: []),
            [pair("康杜特", "Conduit")]
        )
    }

    func testLearnerTokensKeepJoinersInsideWords() {
        XCTAssertEqual(
            DictationCorrectionLearner.tokens("Order ZD-111-3A, it's v1.2 - ok.").map { String($0.text) },
            ["Order", "ZD-111-3A", "it's", "v1.2", "ok"]
        )
    }

    @MainActor
    func testStoreMergesItsOwnListOnceAndNeverOneHermesIntoAnother() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        DictationCustomWords.save(["Offline"], defaults: defaults)
        let store = DictationVocabularyStore(defaults: defaults)
        let a = FakeVocabularyHermes(words: ["Alpha"])
        let b = FakeVocabularyHermes(words: ["Beta"])
        let (idA, idB) = (UUID(), UUID())

        await store.connect(bridge: a, dashboardID: idA, profile: "default")
        XCTAssertEqual(a.words, ["Alpha", "Offline"], "this device's own list merges into the first Hermes")
        XCTAssertEqual(store.words, ["Alpha", "Offline"])
        XCTAssertTrue(store.isShared)

        await store.connect(bridge: b, dashboardID: idB, profile: "default")
        XCTAssertEqual(b.words, ["Beta"], "one Hermes' copy never merges into another's")
        XCTAssertEqual(b.requests, ["GET"])
        XCTAssertEqual(store.words, ["Beta"])
    }

    @MainActor
    func testStoreSendsAChangeItsHermesDidntTakeNextTimeEvenAfterAnother() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DictationVocabularyStore(defaults: defaults)
        let a = FakeVocabularyHermes(words: ["Alpha"])
        let b = FakeVocabularyHermes(words: ["Beta"])
        let (idA, idB) = (UUID(), UUID())
        await store.connect(bridge: a, dashboardID: idA, profile: "default")

        a.failing = true
        store.save(words: ["Alpha", "Apple"], corrections: [])
        await store.settled()
        XCTAssertEqual(a.words, ["Alpha"])
        a.failing = false

        // Another Hermes first: A's change waits for it, and B gets none of it.
        await store.connect(bridge: b, dashboardID: idB, profile: "default")
        XCTAssertEqual(b.words, ["Beta"])
        await store.connect(bridge: a, dashboardID: idA, profile: "default")
        XCTAssertEqual(a.words, ["Alpha", "Apple"])
        XCTAssertEqual(store.words, ["Alpha", "Apple"])

        // Signed out: a change made offline goes to the same Hermes next time.
        store.disconnect()
        store.learn(DictationCorrection(heard: "milan", written: "Milim"))
        await store.connect(bridge: a, dashboardID: idA, profile: "default")
        XCTAssertEqual(a.corrections, [DictationCorrection(heard: "milan", written: "Milim")])
    }

    @MainActor
    func testStoreKeepsAFailedChangeThroughALaterCorrectionAndANewerEdit() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DictationVocabularyStore(defaults: defaults)
        let a = FakeVocabularyHermes(words: ["Alpha"])
        let id = UUID()
        await store.connect(bridge: a, dashboardID: id, profile: "default")

        // A change that failed, then a correction taken: the correction's
        // answer doesn't replace the list here, and the change stays unsent.
        a.failing = true
        store.save(words: ["Alpha", "Apple"], corrections: [])
        await store.settled()
        a.failing = false
        store.learn(DictationCorrection(heard: "milan", written: "Milim"))
        await store.settled()
        XCTAssertEqual(store.words, ["Alpha", "Apple"])
        await store.connect(bridge: a, dashboardID: id, profile: "default")
        XCTAssertEqual(a.words, ["Alpha", "Apple"])

        // Two corrections in a row, the second not taken: the first's answer
        // (without the second) doesn't replace the list here.
        a.failFrom = a.requests.count + 2
        store.learn(DictationCorrection(heard: "con", written: "Conduit"))
        store.learn(DictationCorrection(heard: "zed", written: "Zed"))
        await store.settled()
        XCTAssertTrue(store.corrections.contains(DictationCorrection(heard: "zed", written: "Zed")))
        a.failFrom = nil
        await store.connect(bridge: a, dashboardID: id, profile: "default")
        XCTAssertTrue(a.corrections.contains(DictationCorrection(heard: "zed", written: "Zed")))
    }

    @MainActor
    func testStoreSharesAReadListWhenItsMergeIsNotTaken() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        DictationCustomWords.save(["Offline"], defaults: defaults)
        let store = DictationVocabularyStore(defaults: defaults)
        let a = FakeVocabularyHermes(words: ["Alpha"])
        let id = UUID()

        a.failingMethod = "PUT"
        await store.connect(bridge: a, dashboardID: id, profile: "default")
        XCTAssertTrue(store.isShared, "the Hermes keeps a list, so Settings says it's shared")
        XCTAssertEqual(store.words, ["Alpha", "Offline"])
        XCTAssertEqual(a.words, ["Alpha"])

        a.failingMethod = nil
        await store.connect(bridge: a, dashboardID: id, profile: "default")
        XCTAssertEqual(a.words, ["Alpha", "Offline"])

        // A correction remembered while a merge that fails is on its way stays.
        store.disconnect()
        store.save(words: ["Alpha", "Offline", "Zed"], corrections: [])
        a.failingMethod = "PUT"
        let pair = DictationCorrection(heard: "milan", written: "Milim")
        a.onRequest = { [unowned a] method in
            guard method == "PUT" else { return }
            a.onRequest = nil
            store.learn(pair)
        }
        await store.connect(bridge: a, dashboardID: id, profile: "default")
        XCTAssertTrue(store.isShared)
        XCTAssertEqual(store.words, ["Alpha", "Offline", "Zed"])
        XCTAssertTrue(store.corrections.contains(pair))
        a.failingMethod = nil
        await store.connect(bridge: a, dashboardID: id, profile: "default")
        XCTAssertTrue(a.corrections.contains(pair))
        XCTAssertEqual(a.words, ["Alpha", "Offline", "Zed"])

        // A correction rewritten while a merge that fails is on its way: the
        // newer one stays, not the one in the refused merge.
        store.disconnect()
        let first = DictationCorrection(heard: "zee", written: "Zed A")
        let newer = DictationCorrection(heard: "zee", written: "Zed B")
        store.learn(first)
        a.failingMethod = "PUT"
        a.onRequest = { [unowned a] method in
            guard method == "PUT" else { return }
            a.onRequest = nil
            store.learn(newer)
        }
        await store.connect(bridge: a, dashboardID: id, profile: "default")
        XCTAssertTrue(store.corrections.contains(newer))
        XCTAssertFalse(store.corrections.contains(first))
        a.failingMethod = nil
        await store.connect(bridge: a, dashboardID: id, profile: "default")
        XCTAssertTrue(a.corrections.contains(newer))
    }
}

/// A Hermes keeping the list, in memory.
@MainActor
private final class FakeVocabularyHermes: VoiceConfigurationRequesting {
    var words: [String]
    var corrections: [DictationCorrection] = []
    var failing = false
    /// Fails only this method's requests.
    var failingMethod: String?
    /// Fails from this request on, counted from 1.
    var failFrom: Int?
    var requests: [String] = []
    /// Runs as each request arrives, before it's answered.
    var onRequest: (@MainActor (String) -> Void)?

    init(words: [String]) { self.words = words }

    func requestJSON(path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        requests.append(method)
        onRequest?(method)
        if failing || method == failingMethod || failFrom.map({ requests.count >= $0 }) == true {
            throw URLError(.notConnectedToInternet)
        }
        if method == "PUT", let body, let saved = DictationVocabulary.parse(["vocabulary": body]) {
            (words, corrections) = (saved.words, saved.corrections)
        }
        if method == "POST", let heard = body?["heard"] as? String, let written = body?["written"] as? String {
            corrections = DictationCorrections.canonicalized(corrections + [DictationCorrection(heard: heard, written: written)])
        }
        return ["vocabulary": DictationVocabulary.body(words: words, corrections: corrections)]
    }
}
