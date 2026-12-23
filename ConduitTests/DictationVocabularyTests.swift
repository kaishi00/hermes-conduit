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
        a.onRequest = { [weak a, weak store] method in
            guard method == "PUT", let a, let store else { return }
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
        a.onRequest = { [weak a, weak store] method in
            guard method == "PUT", let a, let store else { return }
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

    func testHostIdentityAndEditsParseOnlyWithBothFields() {
        var answer: [String: Any] = [
            "vocabulary": DictationVocabulary.body(words: ["Alpha"], corrections: []),
            "hermes_id": "hermes-1",
            "edits": true,
        ]
        let host = try? XCTUnwrap(DictationVocabulary.parseHost(answer))
        XCTAssertEqual(host?.hermesID, "hermes-1")
        XCTAssertEqual(host?.supportsEdits, true)

        answer["edits"] = false
        XCTAssertEqual(DictationVocabulary.parseHost(answer)?.supportsEdits, false)
        answer["edits"] = true
        answer["hermes_id"] = ""
        XCTAssertNil(DictationVocabulary.parseHost(answer)?.hermesID)
        XCTAssertEqual(DictationVocabulary.parseHost(answer)?.supportsEdits, false)

        let legacy: [String: Any] = ["vocabulary": ["words": ["Alpha"], "corrections": []]]
        XCTAssertNil(DictationVocabulary.parseHost(legacy)?.hermesID)
        XCTAssertEqual(DictationVocabulary.parseHost(legacy)?.supportsEdits, false)
    }

    func testChangesCoalesceDeletesRewritesAndCaseInsensitiveKeys() {
        let old = (words: ["Alpha", "Beta"], corrections: [pair("milan", "Milim"), pair("zt", "ZD")])
        let new = (words: ["beta", "Gamma"], corrections: [pair("Milan", "Milan K"), pair("zed", "Zed")])
        let edits = DictationVocabulary.changes(from: old, to: new)
        XCTAssertEqual(edits.removeWords, ["Alpha", "Beta"])
        XCTAssertEqual(edits.addWords, ["beta", "Gamma"])
        XCTAssertEqual(edits.setCorrections, [pair("Milan", "Milan K"), pair("zed", "Zed")])
        XCTAssertEqual(edits.removeCorrections, ["zt"])
        XCTAssertFalse(edits.isEmpty)

        let applied = DictationVocabulary.applying(
            edits,
            to: (words: ["alpha", "Remote"], corrections: [pair("MILAN", "old"), pair("remote", "R")])
        )
        XCTAssertEqual(applied.words, ["Remote", "beta", "Gamma"])
        XCTAssertEqual(applied.corrections, [pair("remote", "R"), pair("Milan", "Milan K"), pair("zed", "Zed")])
        XCTAssertTrue(DictationVocabulary.changes(from: old, to: old).isEmpty)
    }

    func testEditsBodyIncludesEveryRequiredArray() {
        let edits = DictationVocabularyEdits(
            addWords: ["Alpha"],
            removeWords: [],
            setCorrections: [pair("milan", "Milim")],
            removeCorrections: ["zt"]
        )
        let body = edits.body(hermesID: "hermes-1")
        XCTAssertEqual(body["hermes_id"] as? String, "hermes-1")
        XCTAssertEqual(body["add_words"] as? [String], ["Alpha"])
        XCTAssertEqual(body["remove_words"] as? [String], [])
        XCTAssertEqual(body["remove_corrections"] as? [String], ["zt"])
        let set = body["set_corrections"] as? [[String: Any]]
        XCTAssertEqual(set?.count, 1)
        XCTAssertEqual(set?.first?["heard"] as? String, "milan")
        XCTAssertEqual(set?.first?["written"] as? String, "Milim")
    }

    @MainActor
    func testStoreSendsPerKeyEditsForSaveDeleteAndCorrectionRewrite() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeVocabularyHermes(words: ["Alpha"], corrections: [pair("milan", "Milim")])
        host.hermesID = "hermes-1"
        host.supportsEdits = true
        let store = DictationVocabularyStore(defaults: defaults)
        let id = UUID()

        await store.connect(bridge: host, dashboardID: id, profile: "default")
        XCTAssertEqual(store.words, ["Alpha"])
        XCTAssertTrue(store.corrections.contains(pair("milan", "Milim")))
        XCTAssertEqual(host.editBodies.count, 0)

        store.save(words: ["Alpha", "Beta"], corrections: store.corrections)
        await store.settled()
        XCTAssertEqual(host.requests.filter { $0 == "PUT" }.count, 0)
        XCTAssertEqual(host.editBodies.count, 1)
        XCTAssertEqual(host.editBodies[0]["hermes_id"] as? String, "hermes-1")
        XCTAssertEqual(host.editBodies[0]["add_words"] as? [String], ["Beta"])
        XCTAssertEqual(host.editBodies[0]["remove_words"] as? [String], [])
        XCTAssertEqual(host.editBodies[0]["remove_corrections"] as? [String], [])
        XCTAssertTrue((host.editBodies[0]["set_corrections"] as? [Any])?.isEmpty == true)

        store.save(words: ["Beta"], corrections: store.corrections)
        await store.settled()
        XCTAssertEqual(host.editBodies.count, 2)
        XCTAssertEqual(host.editBodies[1]["remove_words"] as? [String], ["Alpha"])
        XCTAssertEqual(host.editBodies[1]["add_words"] as? [String], [])

        store.save(words: store.words, corrections: [pair("milan", "Milan K")])
        await store.settled()
        XCTAssertEqual(host.editBodies.count, 3)
        let set = host.editBodies[2]["set_corrections"] as? [[String: Any]]
        XCTAssertEqual(set?.count, 1)
        XCTAssertEqual(set?.first?["heard"] as? String, "milan")
        XCTAssertEqual(set?.first?["written"] as? String, "Milan K")
        XCTAssertEqual(host.editBodies[2]["remove_corrections"] as? [String], [])

        store.save(words: store.words, corrections: [])
        await store.settled()
        XCTAssertEqual(host.editBodies.count, 4)
        XCTAssertEqual(host.editBodies[3]["remove_corrections"] as? [String], ["milan"])
        XCTAssertEqual(host.corrections, [])
        XCTAssertEqual(store.corrections, [])
    }

    @MainActor
    func testOfflineDeletesAndRewritesRebaseOntoRemoteChanges() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeVocabularyHermes(
            words: ["Alpha", "Beta"],
            corrections: [pair("milan", "Milim")]
        )
        host.hermesID = "hermes-2"
        host.supportsEdits = true
        let store = DictationVocabularyStore(defaults: defaults)
        let id = UUID()
        await store.connect(bridge: host, dashboardID: id, profile: "default")

        store.disconnect()
        store.save(
            words: ["Beta"],
            corrections: [pair("milan", "Milan K"), pair("zed", "Zed")]
        )
        // Another device removed Beta and added Gamma and a remote correction.
        host.words = ["Alpha", "Gamma"]
        host.corrections = [pair("milan", "Milim"), pair("remote", "R")]
        await store.connect(bridge: host, dashboardID: id, profile: "default")

        XCTAssertEqual(host.words, ["Gamma"])
        XCTAssertEqual(host.corrections, [pair("remote", "R"), pair("milan", "Milan K"), pair("zed", "Zed")])
        XCTAssertEqual(store.words, ["Gamma"])
        XCTAssertEqual(store.corrections, host.corrections)
        let body = try XCTUnwrap(host.editBodies.last)
        XCTAssertEqual(body["remove_words"] as? [String], ["Alpha"])
        XCTAssertEqual(body["add_words"] as? [String], [], "an untouched local word never re-adds over a remote delete")
        XCTAssertEqual(body["remove_corrections"] as? [String], [])
    }

    @MainActor
    func testRejectedEditKeepsLocalChangeAndRetries() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeVocabularyHermes(words: ["Alpha"])
        host.hermesID = "hermes-3"
        host.supportsEdits = true
        let store = DictationVocabularyStore(defaults: defaults)
        let id = UUID()
        await store.connect(bridge: host, dashboardID: id, profile: "default")

        host.editFailuresRemaining = 1
        store.save(words: ["Alpha", "Beta"], corrections: [])
        await store.settled()
        XCTAssertEqual(store.words, ["Alpha", "Beta"])
        XCTAssertEqual(host.words, ["Alpha"])
        XCTAssertEqual(host.editBodies.count, 1)

        await store.connect(bridge: host, dashboardID: id, profile: "default")
        XCTAssertEqual(host.words, ["Alpha", "Beta"])
        XCTAssertEqual(host.editBodies.count, 2)
        XCTAssertEqual(store.words, ["Alpha", "Beta"])
    }

    @MainActor
    func testRepointedDashboardKeepsOldHostPendingForThatHostOnly() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = FakeVocabularyHermes(words: ["H1"])
        first.hermesID = "host-1"
        first.supportsEdits = true
        let second = FakeVocabularyHermes(words: ["H2"])
        second.hermesID = "host-2"
        second.supportsEdits = true
        let store = DictationVocabularyStore(defaults: defaults)
        let id = UUID()

        await store.connect(bridge: first, dashboardID: id, profile: "default")
        store.disconnect()
        store.save(words: ["H1", "H1 Local"], corrections: [])
        await store.connect(bridge: second, dashboardID: id, profile: "default")
        XCTAssertEqual(second.editBodies.count, 0, "old host pending never goes to the new host")
        XCTAssertEqual(second.words, ["H2"])
        XCTAssertEqual(store.words, ["H2"])
        XCTAssertEqual(first.words, ["H1"])

        await store.connect(bridge: first, dashboardID: id, profile: "default")
        XCTAssertEqual(first.words, ["H1", "H1 Local"])
        XCTAssertEqual(store.words, ["H1", "H1 Local"])
    }

    @MainActor
    func testLegacyPendingWithoutIdentityIsQuarantinedNotSent() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dashboardID = UUID()
        DictationCustomWords.save(["Old Local"], defaults: defaults)
        defaults.set(dashboardID.uuidString, forKey: DictationVocabularyStore.ownerKey)
        defaults.set(true, forKey: DictationVocabularyStore.unsentKey)

        let legacy = FakeVocabularyHermes(words: ["Host"])
        let store = DictationVocabularyStore(defaults: defaults)
        await store.connect(bridge: legacy, dashboardID: dashboardID, profile: "default")
        XCTAssertEqual(legacy.words, ["Host"], "an unverifiable legacy pending list is not merged")
        XCTAssertEqual(legacy.requests, ["GET"])
        XCTAssertEqual(store.words, ["Host"])
        XCTAssertNotNil(defaults.data(forKey: DictationVocabularyStore.stashKey))
    }

    @MainActor
    func testLegacyServerRebasesPendingBeforePutAndKeepsRemoteChanges() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = FakeVocabularyHermes(words: ["Alpha"])
        let store = DictationVocabularyStore(defaults: defaults)
        let id = UUID()
        await store.connect(bridge: legacy, dashboardID: id, profile: "default")
        store.disconnect()
        store.save(words: ["Alpha", "Beta"], corrections: [pair("milan", "Milim")])
        legacy.words = ["Alpha", "Gamma"]
        legacy.corrections = [pair("remote", "R")]
        await store.connect(bridge: legacy, dashboardID: id, profile: "default")

        XCTAssertEqual(legacy.words, ["Alpha", "Gamma", "Beta"])
        XCTAssertEqual(legacy.corrections, [pair("remote", "R"), pair("milan", "Milim")])
        XCTAssertEqual(store.words, legacy.words)
        XCTAssertEqual(store.corrections, legacy.corrections)
        XCTAssertEqual(Array(legacy.requests.suffix(2)), ["GET", "PUT"])
    }

    @MainActor
    func testIdentifiedPendingIsNeverSentToUnverifiedLegacyHost() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identified = FakeVocabularyHermes(words: ["H1"])
        identified.hermesID = "host-id"
        identified.supportsEdits = true
        let legacy = FakeVocabularyHermes(words: ["Legacy"])
        let store = DictationVocabularyStore(defaults: defaults)
        let id = UUID()

        await store.connect(bridge: identified, dashboardID: id, profile: "default")
        store.disconnect()
        store.save(words: ["H1", "Pending"], corrections: [])
        await store.connect(bridge: legacy, dashboardID: id, profile: "default")
        XCTAssertEqual(legacy.requests, ["GET"])
        XCTAssertEqual(legacy.words, ["Legacy"])
        XCTAssertEqual(store.words, ["Legacy"])

        await store.connect(bridge: identified, dashboardID: id, profile: "default")
        XCTAssertEqual(identified.words, ["H1", "Pending"])
    }

    @MainActor
    func testInitialDeviceListMergesToFirstHostOnlyAndHostWinsCollisions() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        DictationCustomWords.save(["conduit", "Offline"], defaults: defaults)
        DictationCorrections.save([pair("Milan", "Milan K"), pair("zt", "ZD")], defaults: defaults)
        let host = FakeVocabularyHermes(words: ["Conduit"], corrections: [pair("milan", "Milim")])
        host.hermesID = "host-merge"
        host.supportsEdits = true
        let store = DictationVocabularyStore(defaults: defaults)
        let id = UUID()
        await store.connect(bridge: host, dashboardID: id, profile: "default")

        XCTAssertEqual(host.words, ["Conduit", "Offline"])
        XCTAssertEqual(host.corrections, [pair("milan", "Milim"), pair("zt", "ZD")])
        let body = try XCTUnwrap(host.editBodies.first)
        XCTAssertEqual(body["add_words"] as? [String], ["Offline"], "host word collision is kept")
        let set = body["set_corrections"] as? [[String: Any]]
        XCTAssertEqual(set?.count, 1)
        XCTAssertEqual(set?.first?["heard"] as? String, "zt", "host correction collision is kept")

        let other = FakeVocabularyHermes(words: ["Other"])
        other.hermesID = "host-other"
        other.supportsEdits = true
        await store.connect(bridge: other, dashboardID: UUID(), profile: "default")
        XCTAssertEqual(other.words, ["Other"])
        XCTAssertEqual(other.editBodies.count, 0)
        XCTAssertEqual(store.words, ["Other"])
    }

    @MainActor
    func testSecondConnectRoundEditsUseRemoteWordsFromFirstReply() async throws {
        let suite = "VocabularyRounds.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DictationVocabularyStore(defaults: defaults)
        store.save(words: ["Mine"], corrections: [])
        let host = FakeVocabularyHermes(words: [])
        host.hermesID = "rounds"
        host.supportsEdits = true
        host.onRequest = { [weak host, weak store] method in
            guard method == "POST", let host, let store else { return }
            if host.editBodies.isEmpty {
                host.words.append("Remote")
                store.save(words: store.words + ["Second"], corrections: [])
            } else if host.editBodies.count == 1 {
                XCTAssertTrue(store.words.contains("Remote"))
                store.save(words: store.words + ["Third"], corrections: [])
            }
        }
        await store.connect(bridge: host, dashboardID: UUID(), profile: "default")
        XCTAssertEqual(host.words, ["Remote", "Mine", "Second", "Third"])
        XCTAssertEqual(store.words, host.words)
    }

    @MainActor
    func testLegacyUpgradeUsesReportedIdentityAndRollbackNeverReplaysUnverifiedEdits() async throws {
        for reportedID in [nil, "same"] as [String?] {
            let suite = "VocabularyUpgrade.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let host = FakeVocabularyHermes(words: [])
            let store = DictationVocabularyStore(defaults: defaults)
            let id = UUID()
            await store.connect(bridge: host, dashboardID: id, profile: "default", reportedID: reportedID)
            store.disconnect()
            store.learn(pair("term", "Old"))
            host.hermesID = "same"
            host.supportsEdits = true
            await store.connect(bridge: host, dashboardID: id, profile: "default")
            XCTAssertEqual(host.editBodies.count, reportedID == nil ? 0 : 1)
            store.learn(pair("term", "New"))
            await store.settled()
            host.hermesID = nil
            host.supportsEdits = false
            await store.connect(bridge: host, dashboardID: id, profile: "default", reportedID: reportedID)
            XCTAssertEqual(host.corrections, [pair("term", "New")])
        }
    }

    @MainActor
    func testAListNamingAnotherHermesThanThePluginReportIsReadAndLeftAlone() async throws {
        let suite = "VocabularyMismatch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeVocabularyHermes(words: ["Host"])
        host.hermesID = "one"
        host.supportsEdits = true
        let store = DictationVocabularyStore(defaults: defaults)
        let id = UUID()
        await store.connect(bridge: host, dashboardID: id, profile: "default", reportedID: "one")
        XCTAssertTrue(store.isShared)
        store.disconnect()
        store.save(words: ["Host", "Offline"], corrections: [])
        func records() throws -> NSDictionary {
            let data = try XCTUnwrap(defaults.data(forKey: DictationVocabularyStore.recordsKey))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
        }
        let kept = try records()
        let owner = defaults.string(forKey: DictationVocabularyStore.ownerKey)
        host.requests = []

        await store.connect(bridge: host, dashboardID: id, profile: "default", reportedID: "two")
        await store.settled()

        XCTAssertEqual(host.requests, ["GET"])
        XCTAssertFalse(store.isShared)
        XCTAssertEqual(store.words, ["Host", "Offline"])
        XCTAssertEqual(try records(), kept)
        XCTAssertEqual(defaults.string(forKey: DictationVocabularyStore.ownerKey), owner)
        XCTAssertEqual(host.words, ["Host"])
    }

    @MainActor
    func testRestoredWordSurvivesLostDeleteReplyAndASecondDashboardClaimingSameID() async throws {
        let suite = "VocabularyUndo.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = FakeVocabularyHermes(words: ["Mine"])
        let b = FakeVocabularyHermes(words: [])
        for host in [a, b] { host.hermesID = "same"; host.supportsEdits = true }
        let store = DictationVocabularyStore(defaults: defaults)
        let id = UUID()
        await store.connect(bridge: a, dashboardID: id, profile: "default")
        a.onRequest = { [weak store] method in
            guard method == "POST" else { return }
            store?.save(words: ["Mine"], corrections: [])
            store?.disconnect()
        }
        store.save(words: [], corrections: [])
        await store.settled()
        XCTAssertTrue(a.words.isEmpty)
        a.onRequest = nil
        await store.connect(bridge: b, dashboardID: UUID(), profile: "default")
        XCTAssertTrue(b.editBodies.isEmpty)
        await store.connect(bridge: a, dashboardID: id, profile: "default")
        XCTAssertEqual(a.words, ["Mine"])
    }

    @MainActor
    func testFirstOfflineEditWithOwnerButNoUsableRecord() async throws {
        for corrupt in [false, true] {
            let suite = "VocabularyMigration.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let key = DictationVocabularyStore.recordsKey
            let id = UUID()
            defaults.set("hermes:\(id.uuidString):same", forKey: DictationVocabularyStore.ownerKey)
            if corrupt { defaults.set(Data([0xff]), forKey: key) }
            DictationCustomWords.save(["Removed", "Untouched"], defaults: defaults)
            let store = DictationVocabularyStore(defaults: defaults)
            store.save(words: ["Untouched", "Mine"], corrections: [])
            let host = FakeVocabularyHermes(words: ["Removed", "Remote"])
            host.hermesID = "same"
            host.supportsEdits = true
            await store.connect(bridge: host, dashboardID: id, profile: "default")
            XCTAssertEqual(host.words, ["Remote", "Mine"])
            if corrupt { XCTAssertEqual(defaults.data(forKey: key + ".unreadable"), Data([0xff])) }
        }
    }

    @MainActor
    func testFullHostDoesNotSendPhantomCorrectionRemoval() async throws {
        let suite = "VocabularyFullPairs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeVocabularyHermes(words: [], corrections: (0..<99).map {
            DictationCorrection(heard: "term-\($0)", written: "name-\($0)")
        })
        host.hermesID = "full"
        host.supportsEdits = true
        let store = DictationVocabularyStore(defaults: defaults)
        let id = UUID()
        await store.connect(bridge: host, dashboardID: id, profile: "default")
        store.disconnect()
        let mine = DictationCorrection(heard: "mine", written: "local")
        store.learn(mine)
        host.corrections.append(.init(heard: "theirs", written: "remote"))
        host.editFailuresRemaining = 1
        await store.connect(bridge: host, dashboardID: id, profile: "default")
        let body = try XCTUnwrap(host.editBodies.first)
        XCTAssertEqual(body["remove_corrections"] as? [String], [])
        XCTAssertTrue(store.corrections.contains(mine))
        host.corrections.removeFirst()
        await store.connect(bridge: host, dashboardID: id, profile: "default")
        XCTAssertTrue(host.corrections.contains(mine))
    }

    @MainActor
    func testFullHostDoesNotEraseOfflineWordOrSendPhantomDelete() async throws {
        let suite = "VocabularyFull.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeVocabularyHermes(words: (0..<99).map { "name-\($0)" })
        host.hermesID = "full"
        host.supportsEdits = true
        let store = DictationVocabularyStore(defaults: defaults)
        let id = UUID()
        await store.connect(bridge: host, dashboardID: id, profile: "default")
        store.disconnect()
        store.save(words: store.words + ["Mine"], corrections: [])
        host.words.append("Theirs")
        host.editFailuresRemaining = 1
        await store.connect(bridge: host, dashboardID: id, profile: "default")
        let body = try XCTUnwrap(host.editBodies.first)
        XCTAssertEqual(body["add_words"] as? [String], ["Mine"])
        XCTAssertEqual(body["remove_words"] as? [String], [])
        XCTAssertTrue(store.words.contains("Mine"))
        host.words.removeFirst()
        await store.connect(bridge: host, dashboardID: id, profile: "default")
        XCTAssertTrue(host.words.contains("Theirs"))
        XCTAssertTrue(host.words.contains("Mine"))
    }

    @MainActor
    func testRewriteDuringFirstReadOverridesHostCollision() async throws {
        let suite = "VocabularyRewrite.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeVocabularyHermes(words: [], corrections: [.init(heard: "zed", written: "Host")])
        host.hermesID = "first"
        host.supportsEdits = true
        let store = DictationVocabularyStore(defaults: defaults)
        let newer = DictationCorrection(heard: "zed", written: "New")
        host.onRequest = { [weak store] method in
            if method == "GET" { store?.learn(newer) }
        }
        await store.connect(bridge: host, dashboardID: UUID(), profile: "default")
        XCTAssertEqual(host.corrections, [newer])
        XCTAssertEqual(store.corrections, [newer])
    }

    @MainActor
    func testOverlappingFirstConnectsMergeDeviceListOnce() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        DictationCustomWords.save(["Offline"], defaults: defaults)
        let a = FakeVocabularyHermes(words: ["Alpha"])
        a.hermesID = "overlap-a"
        a.supportsEdits = true
        let b = FakeVocabularyHermes(words: ["Beta"])
        b.hermesID = "overlap-b"
        b.supportsEdits = true
        var resumeA: (@MainActor () -> Void)?
        a.getWait = { [weak a] continuation in
            a?.getStarted = true
            resumeA = { continuation.resume() }
        }
        let store = DictationVocabularyStore(defaults: defaults)
        let idA = UUID()
        let idB = UUID()
        let taskA = Task { await store.connect(bridge: a, dashboardID: idA, profile: "default") }
        while !a.getStarted { await Task.yield() }
        let taskB = Task { await store.connect(bridge: b, dashboardID: idB, profile: "default") }
        try await Task.sleep(for: .milliseconds(10))
        resumeA?()
        await taskA.value
        await taskB.value

        XCTAssertEqual(a.words, ["Alpha", "Offline"], "the first connect completes and merges the device's list once")
        XCTAssertEqual(b.words, ["Beta"], "the overlapping connect does not merge the device's list again")
        XCTAssertEqual(a.editBodies.count, 1)
        XCTAssertEqual(b.editBodies.count, 0)
        XCTAssertEqual(store.words, ["Beta"])
        XCTAssertEqual(store.hostDashboardID, idB)
    }

    @MainActor
    func testConnectGivesUpAfterThreeEditRoundsButSharesAndRetries() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeVocabularyHermes(words: ["Alpha"])
        host.hermesID = "host-rounds"
        host.supportsEdits = true
        let store = DictationVocabularyStore(defaults: defaults)
        let id = UUID()
        await store.connect(bridge: host, dashboardID: id, profile: "default")
        store.disconnect()
        store.save(words: ["Alpha", "Seed"], corrections: [])

        var extra = ["Extra1", "Extra2", "Extra3"]
        host.onRequest = { [weak host, weak store] method in
            guard method == "POST", let host, let store, !extra.isEmpty,
                  host.editBodies.count < 3 else { return }
            let next = extra.removeFirst()
            store.save(words: store.words + [next], corrections: store.corrections)
        }
        await store.connect(bridge: host, dashboardID: id, profile: "default")
        XCTAssertTrue(store.isShared, "connect still shares the read list after giving up")
        XCTAssertEqual(host.editBodies.count, 3)
        XCTAssertFalse(host.words.contains("Extra3"))
        XCTAssertTrue(store.words.contains("Extra3"), "the unmerged local edit stays pending")

        host.onRequest = nil
        await store.connect(bridge: host, dashboardID: id, profile: "default")
        XCTAssertEqual(host.editBodies.count, 4)
        XCTAssertTrue(host.words.contains("Extra3"))
        XCTAssertEqual(store.words, host.words)
    }

    @MainActor
    func testEditMadeDuringAnEditAwaitIsNotClobberedAndSendsNext() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeVocabularyHermes(words: ["Alpha"])
        host.hermesID = "host-fresh"
        host.supportsEdits = true
        let store = DictationVocabularyStore(defaults: defaults)
        await store.connect(bridge: host, dashboardID: UUID(), profile: "default")

        host.onRequest = { [weak host, weak store] method in
            guard method == "POST", let host, let store, host.editBodies.isEmpty else { return }
            store.save(words: ["Alpha", "Beta", "Gamma"], corrections: [])
        }
        store.save(words: ["Alpha", "Beta"], corrections: [])
        await store.settled()
        await store.settled()
        XCTAssertEqual(store.words, ["Alpha", "Beta", "Gamma"])
        XCTAssertEqual(host.words, ["Alpha", "Beta", "Gamma"])
        XCTAssertEqual(host.editBodies.count, 2)
        XCTAssertEqual(host.editBodies[1]["add_words"] as? [String], ["Gamma"])
    }

    @MainActor
    func testNewHostLearnUsesSetCorrectionEdit() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeVocabularyHermes(words: ["Alpha"])
        host.hermesID = "host-learn"
        host.supportsEdits = true
        let store = DictationVocabularyStore(defaults: defaults)
        await store.connect(bridge: host, dashboardID: UUID(), profile: "default")
        let pair = DictationCorrection(heard: "milan", written: "Milim")
        store.learn(pair)
        await store.settled()
        XCTAssertEqual(host.paths.last, DictationVocabulary.editsPath)
        XCTAssertEqual(host.editBodies.count, 1)
        let set = host.editBodies[0]["set_corrections"] as? [[String: Any]]
        XCTAssertEqual(set?.count, 1)
        XCTAssertEqual(set?.first?["heard"] as? String, "milan")
        XCTAssertEqual(host.corrections, [pair])
        XCTAssertEqual(store.corrections, [pair])
    }

    @MainActor
    func testLegacyLearnStillUsesLearnEndpointWhenNothingElseIsPending() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = FakeVocabularyHermes(words: ["Alpha"])
        let store = DictationVocabularyStore(defaults: defaults)
        await store.connect(bridge: legacy, dashboardID: UUID(), profile: "default")
        let pair = DictationCorrection(heard: "milan", written: "Milim")
        store.learn(pair)
        await store.settled()
        XCTAssertEqual(legacy.paths.last, DictationVocabulary.learnPath)
        XCTAssertEqual(legacy.corrections, [pair])
        XCTAssertEqual(store.corrections, [pair])
    }

    @MainActor
    func testLegacyActiveSaveFreshReadsAndRebasesBeforePut() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = FakeVocabularyHermes(words: ["Alpha"])
        let store = DictationVocabularyStore(defaults: defaults)
        await store.connect(bridge: legacy, dashboardID: UUID(), profile: "default")
        legacy.words = ["Alpha", "Remote"]
        store.save(words: ["Alpha", "Mine"], corrections: [])
        await store.settled()
        XCTAssertEqual(Array(legacy.requests.suffix(2)), ["GET", "PUT"])
        XCTAssertEqual(legacy.words, ["Alpha", "Remote", "Mine"])
        XCTAssertEqual(store.words, ["Alpha", "Remote", "Mine"])
    }

    @MainActor
    func testCorruptStashIsIgnoredAndConnectStillWorks() async throws {
        let suite = "DictationVocabularyStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("not a stash".utf8), forKey: DictationVocabularyStore.stashKey)
        let host = FakeVocabularyHermes(words: ["Alpha"])
        host.hermesID = "host-stash"
        host.supportsEdits = true
        let store = DictationVocabularyStore(defaults: defaults)
        await store.connect(bridge: host, dashboardID: UUID(), profile: "default")
        XCTAssertEqual(store.words, ["Alpha"])
        XCTAssertTrue(store.isShared)
    }
}

/// A Hermes keeping the list, in memory.
@MainActor
private final class FakeVocabularyHermes: VoiceConfigurationRequesting {
    var words: [String]
    var corrections: [DictationCorrection] = []
    var hermesID: String?
    var supportsEdits = false
    var failing = false
    /// Fails only this method's requests.
    var failingMethod: String?
    /// Fails from this request on, counted from 1.
    var failFrom: Int?
    /// Refuses this many edits requests before accepting one.
    var editFailuresRemaining = 0
    var requests: [String] = []
    var paths: [String] = []
    var editBodies: [[String: Any]] = []
    /// Holds a GET until the continuation is resumed (overlapping connects).
    var getWait: ((CheckedContinuation<Void, Never>) -> Void)?
    var getStarted = false
    /// Runs as each request arrives, before it's answered.
    var onRequest: (@MainActor (String) -> Void)?

    init(words: [String], corrections: [DictationCorrection] = []) {
        self.words = words
        self.corrections = corrections
    }

    private func answer() -> [String: Any] {
        var answer: [String: Any] = [
            "vocabulary": DictationVocabulary.body(words: words, corrections: corrections),
        ]
        if let hermesID {
            answer["hermes_id"] = hermesID
            if supportsEdits { answer["edits"] = true }
        }
        return answer
    }

    func requestJSON(path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        requests.append(method)
        paths.append(path)
        onRequest?(method)
        if method == "GET", let getWait {
            self.getWait = nil
            await withCheckedContinuation { continuation in
                getWait(continuation)
            }
        }
        if failing || method == failingMethod || failFrom.map({ requests.count >= $0 }) == true {
            throw URLError(.notConnectedToInternet)
        }
        if method == "POST", path.hasPrefix(DictationVocabulary.editsPath) {
            let body = body ?? [:]
            editBodies.append(body)
            if editFailuresRemaining > 0 {
                editFailuresRemaining -= 1
                throw URLError(.badServerResponse)
            }
            guard let sentID = body["hermes_id"] as? String,
                  let addWords = body["add_words"] as? [String],
                  let removeWords = body["remove_words"] as? [String],
                  let setItems = body["set_corrections"] as? [[String: Any]],
                  let removeCorrections = body["remove_corrections"] as? [String] else {
                throw URLError(.badServerResponse)
            }
            guard sentID == hermesID else { throw URLError(.badServerResponse) }
            let setCorrections = setItems.compactMap { item -> DictationCorrection? in
                guard let heard = item["heard"] as? String, let written = item["written"] as? String else { return nil }
                return DictationCorrection(heard: heard, written: written)
            }
            guard setCorrections.count == setItems.count else { throw URLError(.badServerResponse) }
            let edits = DictationVocabularyEdits(
                addWords: addWords,
                removeWords: removeWords,
                setCorrections: setCorrections,
                removeCorrections: removeCorrections
            )
            let applied = DictationVocabulary.applying(edits, to: (words: words, corrections: corrections))
            (words, corrections) = (applied.words, applied.corrections)
            return answer()
        }
        if method == "PUT", let body, let saved = DictationVocabulary.parse(["vocabulary": body]) {
            (words, corrections) = (saved.words, saved.corrections)
        }
        if method == "POST", path.hasPrefix(DictationVocabulary.learnPath),
           let heard = body?["heard"] as? String, let written = body?["written"] as? String {
            corrections = DictationCorrections.canonicalized(
                corrections + [DictationCorrection(heard: heard, written: written)])
        }
        return answer()
    }
}
