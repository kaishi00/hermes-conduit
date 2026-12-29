//
//  VoiceSpokenControlTests.swift
//  Conduit
//
//  Configurable spoken Voice controls: Stop phrases (existing semantics,
//  now editable) and End Conversation phrases (new category that closes the
//  Voice session through the existing Close teardown path).
//

import XCTest
@testable import Conduit

// MARK: - Matching and canonicalization

@MainActor
final class VoiceSpokenCommandMatchingTests: XCTestCase {
    func testNewPreferencesFollowTheAppLanguageBuiltIns() {
        let preferences = VoiceProfilePreferences()
        XCTAssertNil(preferences.spokenStopPhrases)
        XCTAssertNil(preferences.spokenEndConversationPhrases)
        XCTAssertEqual(preferences.resolvedSpokenStopPhrases, VoiceSpokenCommandDefaults.stopPhrases)
        XCTAssertEqual(preferences.resolvedSpokenEndConversationPhrases, VoiceSpokenCommandDefaults.endConversationPhrases)
    }

    func testBuiltInsFollowThePinnedAppLanguage() {
        let standardDefaults = UserDefaults.standard
        defer { standardDefaults.removeObject(forKey: AppLanguageStore.defaultsKey) }

        standardDefaults.set("en", forKey: AppLanguageStore.defaultsKey)
        XCTAssertEqual(VoiceSpokenCommandDefaults.stopPhrases, ["stop", "stop talking", "be quiet"])
        XCTAssertEqual(VoiceSpokenCommandDefaults.endConversationPhrases, ["goodbye", "bye", "end conversation", "that's all"])

        standardDefaults.set("zh-Hans", forKey: AppLanguageStore.defaultsKey)
        XCTAssertEqual(VoiceSpokenCommandDefaults.stopPhrases, ["停止", "别说了", "不要说了"])
        XCTAssertEqual(VoiceSpokenCommandDefaults.endConversationPhrases, ["再见", "拜拜", "结束对话", "就这样吧"])
        XCTAssertEqual(VoiceProfilePreferences().resolvedSpokenStopPhrases, ["停止", "别说了", "不要说了"])

        standardDefaults.set("ja", forKey: AppLanguageStore.defaultsKey)
        XCTAssertTrue(VoiceSpokenCommandDefaults.stopPhrases.contains("ストップ"))
        XCTAssertFalse(VoiceSpokenCommandDefaults.stopPhrases.contains("stop"))
        XCTAssertTrue(VoiceSpokenCommandDefaults.endConversationPhrases.contains("さようなら"))
    }

    func testEveryLanguageHasItsOwnBuiltIns() {
        let standardDefaults = UserDefaults.standard
        defer { standardDefaults.removeObject(forKey: AppLanguageStore.defaultsKey) }
        for language in AppLanguage.selectable {
            standardDefaults.set(language.rawValue, forKey: AppLanguageStore.defaultsKey)
            let stop = VoiceSpokenCommandDefaults.stopPhrases
            let end = VoiceSpokenCommandDefaults.endConversationPhrases
            XCTAssertFalse(stop.isEmpty, "\(language.rawValue) has no stop phrases")
            XCTAssertFalse(end.isEmpty, "\(language.rawValue) has no goodbye phrases")
            XCTAssertTrue(Set(stop.map(VoiceSpokenCommands.canonicalized)).isDisjoint(with: end.map(VoiceSpokenCommands.canonicalized)),
                          "\(language.rawValue) uses one phrase for both stop and goodbye")
            XCTAssertFalse(stop.contains { $0.contains("|") }, "\(language.rawValue) stop phrases were not split")
        }
    }

    func testMissingCatalogEntryFallsBackToEnglish() {
        XCTAssertEqual(
            VoiceSpokenCommandDefaults.phrases(catalogValue: "Built-in stop phrases", key: "Built-in stop phrases", fallback: ["stop"]),
            ["stop"])
        XCTAssertEqual(
            VoiceSpokenCommandDefaults.phrases(catalogValue: "Halt | Stop |halt||", key: "Built-in stop phrases", fallback: ["stop"]),
            ["Halt", "Stop"])
    }

    func testOlderPreferenceBlobWithoutEndConversationFieldDecodesWithDefaults() throws {
        let data = try XCTUnwrap(
            #"{"outputMuted":true,"continueWakeConversation":false,"spokenStopPhrases":["stop"]}"#
                .data(using: .utf8)
        )
        let preferences = try JSONDecoder().decode(VoiceProfilePreferences.self, from: data)

        XCTAssertNil(preferences.spokenEndConversationPhrases)
        XCTAssertEqual(preferences.spokenStopPhrases, ["stop"])
        XCTAssertTrue(preferences.outputMuted)
        XCTAssertTrue(preferences.continuousConversation, "absent continuousConversation still decodes as ON")
        XCTAssertEqual(preferences.resolvedTranscriptionMode, .hermes)
    }

    func testSpokenCommandMatchingAllowsHowLiveModelsTranscribeAGoodbye() {
        let phrases = VoiceSpokenCommands.legacyEndConversationPhrases
        for utterance in ["Goodbye.", " Good bye.", "Good-bye!", "Okay, goodbye.", "Alright, bye bye!",
                          "Bye, thanks!", "Thank you, goodbye.", "Bye for now.", "That\u{2019}s all, thanks.", "好的，再见。"] {
            XCTAssertTrue(VoiceSpokenCommands.matchesSpokenCommand(utterance, phrases: phrases), utterance)
        }
        for utterance in ["goodbye to the old server", "say goodbye to Sam", "Thanks.", "Okay.", "bye the way, one more thing", ""] {
            XCTAssertFalse(VoiceSpokenCommands.matchesSpokenCommand(utterance, phrases: phrases), utterance)
        }
    }

    func testSpokenCommandMatchingTakesDifferentEndPhrasesBackToBack() {
        let phrases = VoiceSpokenCommands.legacyEndConversationPhrases
        for utterance in ["Bye Goodbye", "Bye. Goodbye.", "Okay, bye, goodbye, thanks!", "That's all, bye."] {
            XCTAssertTrue(VoiceSpokenCommands.matchesSpokenCommand(utterance, phrases: phrases), utterance)
        }
        XCTAssertFalse(VoiceSpokenCommands.matchesSpokenCommand("bye bye bye bye", phrases: phrases), "At most three")
        XCTAssertFalse(VoiceSpokenCommands.matchesSpokenCommand("Bye, I mean, goodbye to the old server", phrases: phrases))
    }

    func testAskingToEndCallTakesHangUpRequestsAndTheEndCallMarker() {
        let phrases = ["goodbye"]
        for utterance in ["End the call.", "Hang up please.", "Okay, you can hang up.", "Cool. Okay, goodbye."] {
            XCTAssertTrue(VoiceSpokenCommands.asksToEndCall(utterance, endPhrases: phrases), utterance)
        }
        for utterance in ["Hang up the laundry reminder", "End the call with Alex at five", "Tell Sam goodbye"] {
            XCTAssertFalse(VoiceSpokenCommands.asksToEndCall(utterance, endPhrases: phrases), utterance)
        }
        XCTAssertTrue(VoiceSpokenCommands.isEndCallMarker("End call:"))
        XCTAssertTrue(VoiceSpokenCommands.isEndCallMarker("  end-call: goodbye"))
        XCTAssertFalse(VoiceSpokenCommands.isEndCallMarker("Hang up: the posters in the garage"))
        XCTAssertTrue(VoiceSpokenCommands.isEndCallMarker("End the call: the user said goodbye"))
        XCTAssertFalse(VoiceSpokenCommands.isEndCallMarker("Send: end call reminders"))
        XCTAssertFalse(VoiceSpokenCommands.asksToEndCall("End the call.", endPhrases: []), "An emptied end list turns ending by voice off")
    }

    /// Issue 5431: the words a handoff was made on may not be all of them.
    func testWordsThatMayStillBecomeAHangUpAreToldFromOtherWords() {
        let phrases = ["goodbye"]
        for open in ["Hang", "Okay, hang", "Hang up", "End the", "end this", "goodbye"] {
            XCTAssertTrue(VoiceSpokenCommands.mayGoOnToHangUp(open, endPhrases: phrases), open)
            XCTAssertFalse(VoiceSpokenCommands.mayGoOnToHangUp(open, endPhrases: []), open)
        }
        for open in ["Hang up.", "Goodbye!", "Go ahead", "You can", "Don't hang", "Hang on", "Check the weather", ""] {
            XCTAssertFalse(VoiceSpokenCommands.mayGoOnToHangUp(open, endPhrases: phrases), open)
        }
        for (before, tail, ends) in [("Please don't", " hang up.", false), ("Tell Sam", " goodbye.", false), ("End the", " call.", true),
                                     ("What's the weather?", " Goodbye.", true), ("Hang up", " the laundry.", false),
                                     ("Check the weather", " Goodbye.", true)] {
            XCTAssertEqual(VoiceSpokenCommands.tailEndsCall(tail, after: before, endPhrases: phrases), ends, before + tail)
        }
    }

    /// What follows a handoff belongs to the words it took for a few
    /// seconds, whether or not the model spoke in between.
    func testWordsBegunSoonAfterAHandoffFinishTheOnesItTook() {
        var words = LiveHandedOverWords()
        XCTAssertNil(words.finish(at: 1))
        words.took("Please don't", at: 2)
        words.heard(at: 6)
        words.heard(at: 20)
        XCTAssertEqual(words.finish(at: 23), "Please don't", "counted from when they began, not when they ended")
        XCTAssertNil(words.finish(at: 24), "once")
        words.took("Check the weather", at: 30)
        words.heard(at: 35.1)
        XCTAssertNil(words.finish(at: 36))
    }

    /// A goodbye after a request, once the call is back: the call ends when
    /// the model is done, not at its first finished turn.
    func testLeavingWaitsForTheRequestSaidBeforeTheGoodbye() {
        var leaving = LiveLeaveTaking()
        leaving.modelFinished(at: 0)
        XCTAssertFalse(leaving.isDue(at: 100), "any other call")
        leaving.start(at: 0)
        leaving.modelSpeaks(at: 1)
        leaving.modelFinished(at: 2)
        XCTAssertFalse(leaving.isDue(at: 4.9))
        XCTAssertTrue(leaving.isDue(at: 5))
        // Handed over after "Sure.", then said to be on its way.
        leaving.handedOver("a", at: 4)
        leaving.modelFinished(at: 6)
        XCTAssertFalse(leaving.isDue(at: 20))
        leaving.told("a", at: 20)
        leaving.modelSpeaks(at: 21)
        leaving.modelFinished(at: 24)
        XCTAssertFalse(leaving.isDue(at: 26.9))
        XCTAssertTrue(leaving.isDue(at: 27))
        // One of two cancelled: the other's answer is still to come.
        leaving.start(at: 27)
        leaving.handedOver("chat", at: 27)
        leaving.handedOver("job", at: 27)
        leaving.told("job", at: 28)
        leaving.modelFinished(at: 28)
        XCTAssertFalse(leaving.isDue(at: 42))
        leaving.told("chat", at: 29)
        leaving.modelFinished(at: 29)
        XCTAssertTrue(leaving.isDue(at: 32))
        // A model that says nothing, or work that takes long.
        leaving.start(at: 30)
        XCTAssertTrue(leaving.isDue(at: 45))
        leaving.handedOver("a", at: 31)
        XCTAssertTrue(leaving.isDue(at: 46))
        // Its request is still being put right.
        XCTAssertFalse(leaving.isDue(at: 60, holding: true))
        XCTAssertTrue(leaving.isDue(at: 61, holding: true))
        // Down again: it waits to hear whether they say something else.
        leaving.pause(at: 61)
        XCTAssertFalse(leaving.isDue(at: 1_000))
        leaving.resume(at: 1_000)
        XCTAssertFalse(leaving.isDue(at: 1_014))
        XCTAssertTrue(leaving.isDue(at: 1_015))
        leaving.pause(at: 1_015)
        leaving.cancel()
        XCTAssertFalse(leaving.isDue(at: 1_000))
        leaving.resume(at: 1_000)
        XCTAssertFalse(leaving.isDue(at: 2_000), "nothing to resume")
    }

    /// Said out loud once the call is back, a goodbye waits for what they
    /// asked for in the drop: while it's written, and until the model is done
    /// with it (issue 5552).
    func testAGoodbyeOutLoudWaitsForTheWordsOfADrop() {
        var leaving = LiveLeaveTaking()
        XCTAssertFalse(leaving.isUnsettled(at: 0), "any other call ends at once")
        let drop = leaving.written()
        XCTAssertTrue(leaving.isUnsettled(at: 0))
        leaving.start(at: 0)
        // The model answers the goodbye before it has the words.
        leaving.modelFinished(at: 1)
        XCTAssertFalse(leaving.isDue(at: 60), "never while they're being written")
        leaving.came(drop)
        XCTAssertTrue(leaving.stands(over: drop))
        leaving.asks(at: 4)
        XCTAssertFalse(leaving.isDue(at: 18.9))
        leaving.modelFinished(at: 6)
        XCTAssertFalse(leaving.isDue(at: 8.9))
        XCTAssertTrue(leaving.isDue(at: 9))
        // Said again after the words went, before and right after the answer.
        leaving.asks(at: 20)
        leaving.cancel()
        XCTAssertTrue(leaving.isUnsettled(at: 60), "not answered yet")
        leaving.modelFinished(at: 60)
        XCTAssertTrue(leaving.isUnsettled(at: 62))
        leaving.start(at: 62)
        XCTAssertTrue(leaving.isDue(at: 65), "answered: only quiet is waited for")
        leaving.cancel()
        XCTAssertFalse(leaving.isUnsettled(at: 64), "settled long enough")
    }

    /// The words of a later drop take a goodbye back; those of an earlier one,
    /// still being written, don't.
    func testAGoodbyeStandsOnlyOverWhatWasSaidBeforeIt() {
        var leaving = LiveLeaveTaking()
        let first = leaving.written()
        XCTAssertFalse(leaving.stands(over: first), "no goodbye yet")
        leaving.start(at: 0)
        leaving.pause(at: 1)
        let second = leaving.written()
        leaving.came(first)
        XCTAssertTrue(leaving.stands(over: first))
        XCTAssertFalse(leaving.stands(over: second))
        XCTAssertTrue(leaving.isWriting)
        leaving.came(second)
        XCTAssertFalse(leaving.isDue(at: 100), "still down")
        leaving.resume(at: 100)
        XCTAssertFalse(leaving.isDue(at: 114))
        XCTAssertTrue(leaving.isDue(at: 115))
    }

    /// The goodbye of the first drop never covers what was said in the second,
    /// however late it is checked.
    func testAGoodbyeCheckedLateNeverCoversLaterWords() {
        var leaving = LiveLeaveTaking()
        let first = leaving.written()
        leaving.start(at: 0)
        leaving.pause(at: 1)
        let second = leaving.written()
        leaving.came(first)
        leaving.start(at: 2, after: first)
        XCTAssertFalse(leaving.stands(over: second))
        leaving.start(at: 3)
        XCTAssertTrue(leaving.stands(over: second))
        leaving.start(at: 4, after: first)
        XCTAssertTrue(leaving.stands(over: second), "said again since")
    }

    /// The model going on is not quiet, and its own end keeps the late words
    /// of the goodbye it heard from taking it back.
    func testTheModelGoingOnAndItsOwnEnd() {
        var leaving = LiveLeaveTaking()
        leaving.asks(at: 0)
        leaving.modelFinished(at: 1)
        leaving.modelSpeaks(at: 2)
        leaving.modelFinished(at: 6)
        XCTAssertTrue(leaving.isUnsettled(at: 7), "quiet for one second")
        XCTAssertFalse(leaving.isUnsettled(at: 9.5))
        leaving.modelSpeaks(at: 20)
        leaving.modelFinished(at: 21)
        XCTAssertFalse(leaving.isUnsettled(at: 21), "settled long before")

        let ends = ["goodbye"]
        XCTAssertTrue(leaving.takesBack("Goodbye", at: 21, endPhrases: ends))
        leaving.start(at: 21)
        leaving.modelEnds(at: 21)
        XCTAssertFalse(leaving.takesBack(finished: "I have to go, talk later.", at: 21.5, endPhrases: ends), "what the model closed it on")
        for piece in ["Okay,", " good", "bye", " then, talk to you soon."] {
            XCTAssertFalse(leaving.takesBack(piece, at: 22, endPhrases: ends), piece)
        }
        XCTAssertFalse(leaving.takesBack(finished: "Okay, goodbye then, talk to you soon.", at: 22, endPhrases: ends))
        XCTAssertTrue(leaving.takesBack("Goodbye", at: 23.5, endPhrases: ends))
        leaving.cancel()
        XCTAssertTrue(leaving.takesBack("Goodbye", at: 22, endPhrases: ends))

        // A word cut in two by the model's end is read whole; one that was all there isn't joined to the next.
        for (open, piece, takesBack) in [("Okay, Goodb", "ye then, talk to you soon.", false), ("Okay, goodbye", " Wait, don't hang up.", true),
                                         ("", "ye then, talk to you soon.", true)] {
            leaving.start(at: 25)
            leaving.modelEnds(at: 25, open: open)
            XCTAssertEqual(leaving.takesBack(piece, at: 25.5, endPhrases: ends), takesBack, open + piece)
        }
        // One said first doesn't cover what they say after it.
        leaving.start(at: 26)
        leaving.modelEnds(at: 26)
        XCTAssertFalse(leaving.takesBack("Goodbye.", at: 26.2, endPhrases: ends))
        XCTAssertTrue(leaving.takesBack(" Wait, don't hang up.", at: 26.4, endPhrases: ends))
        leaving.modelEnds(at: 26)
        XCTAssertFalse(leaving.takesBack("Goodbye.", at: 26.2, endPhrases: ends))
        XCTAssertFalse(leaving.takesBack(finished: "Goodbye.", at: 26.3, endPhrases: ends))
        XCTAssertTrue(leaving.takesBack("Wait, one more thing.", at: 26.5, endPhrases: ends))
        // "Goodbye" counts whatever their list holds, whole or in pieces.
        leaving.start(at: 27)
        leaving.modelEnds(at: 27)
        for piece in ["Good", "bye then, talk to you soon."] {
            XCTAssertFalse(leaving.takesBack(piece, at: 27.5, endPhrases: ["later"]), piece)
        }

        // Anything else keeps the call, however soon after.
        for words in ["Wait, don't hang up.", "One more thing.", "Goo"] {
            leaving.start(at: 30)
            leaving.modelEnds(at: 30)
            XCTAssertEqual(leaving.takesBack(words, at: 31, endPhrases: ends), words != "Goo", words)
            XCTAssertTrue(leaving.takesBack(finished: words, at: 31, endPhrases: ends), words)
        }
    }

    /// A turn can come whole, with no pieces before it: one that asks to stay
    /// keeps the call, any other is what the model closed it on.
    func testATurnThatComesWholeAndAsksToStayKeepsTheCall() {
        var leaving = LiveLeaveTaking()
        for (turn, takesBack) in [("Wait, don't hang up.", true), ("Goodbye. No, wait!", true), ("Please don't say goodbye yet.", true),
                                  ("Hold on a second.", true), ("Hang on just a second.", true), ("Wait a while.", true), ("Goodbye.", false), ("I have to go, talk later.", false),
                                  ("Wait, never mind. Goodbye.", false), ("Wait a second goodbye.", false), ("No, I don't. Hang up.", false), ("I don't, bye!", false)] {
            leaving.start(at: 30)
            leaving.modelEnds(at: 30)
            XCTAssertEqual(leaving.takesBack(finished: turn, at: 31, endPhrases: ["goodbye"]), takesBack, turn)
        }
    }

    /// Words that were no goodbye give the next one its whole wait.
    func testAnOldDeadlineNeverEndsANewGoodbye() {
        var leaving = LiveLeaveTaking()
        leaving.asks(at: 0)
        leaving.start(at: 1)
        leaving.cancel()
        leaving.wentOn()
        leaving.start(at: 15)
        XCTAssertFalse(leaving.isDue(at: 29))
        XCTAssertTrue(leaving.isDue(at: 30))
    }

    /// The answer to other work leaves the wait as it is.
    func testAnotherAnswerNeverLengthensTheWait() {
        var leaving = LiveLeaveTaking()
        leaving.handedOver("ordinary", at: 0)
        leaving.asks(at: 1)
        leaving.start(at: 2)
        leaving.modelFinished(at: 3)
        leaving.told("ordinary", at: 5.5)
        XCTAssertTrue(leaving.isDue(at: 6))
    }

    func testWhatMayBeAGoodbye() {
        for words in ["Bye, talk to you soon.", "Okay, goodbye then", "Hang", "Good", "Okay", "Thank", "All", "That's", "\u{90A3}\u{5C31}\u{518D}\u{89C1}\u{5566}"] {
            XCTAssertTrue(VoiceSpokenCommands.mayBeGoodbye(words, endPhrases: ["goodbye", "that's all", "\u{518D}\u{89C1}"]), words)
        }
        for words in ["Wait, don't hang up", "Don't say goodbye yet", "Good idea", "Hang the coat", "Byers"] {
            XCTAssertFalse(VoiceSpokenCommands.mayBeGoodbye(words, endPhrases: ["goodbye", "that's all"]), words)
        }
    }

    /// "On it." isn't the end of a request it handed over: its answer is, or
    /// the longest wait. A later drop's request doesn't make that forgotten,
    /// and work from before any drop never holds the call.
    func testAnUnansweredHandoffKeepsTheRequestUnsettled() {
        var leaving = LiveLeaveTaking()
        leaving.handedOver("ordinary", at: 0)
        leaving.asks(at: 1)
        leaving.modelFinished(at: 2)
        XCTAssertFalse(leaving.isUnsettled(at: 5.5), "work from before the drop")

        leaving.asks(at: 10)
        leaving.handedOver("first", at: 10)
        leaving.modelFinished(at: 11)
        XCTAssertTrue(leaving.isUnsettled(at: 20))
        XCTAssertFalse(leaving.isUnsettled(at: 26.5), "never long")
        leaving.asks(at: 20)
        leaving.modelFinished(at: 21)
        XCTAssertTrue(leaving.isUnsettled(at: 30), "the first is still owed")
        leaving.told("first", at: 30)
        XCTAssertTrue(leaving.isUnsettled(at: 32), "it has yet to say it")
        XCTAssertFalse(leaving.isUnsettled(at: 33.5))
    }

    /// Saying goodbye again never puts the end off; the model at work does.
    func testAGoodbyeSaidAgainKeepsTheFirstDeadline() {
        var leaving = LiveLeaveTaking()
        leaving.asks(at: 0)
        leaving.start(at: 1)
        for time in [5.0, 10, 15] {
            leaving.cancel()
            leaving.cancel()
            leaving.start(at: time)
        }
        XCTAssertFalse(leaving.isDue(at: 15.5))
        XCTAssertTrue(leaving.isDue(at: 16))
        leaving.cancel()
        leaving.modelSpeaks(at: 16)
        leaving.start(at: 17)
        XCTAssertFalse(leaving.isDue(at: 31))
        XCTAssertTrue(leaving.isDue(at: 32))
    }

    /// Dropped right after "Sure.", the request isn't settled however long the
    /// call is down; settled before the drop, it is. Work handed over keeps
    /// its wait when the goodbye comes after it.
    func testADropRightAfterTheModelsFirstWordLeavesTheRequestUnsettled() {
        for (quiet, unsettled) in [(1.0, true), (10, false)] {
            var leaving = LiveLeaveTaking()
            leaving.asks(at: 0)
            leaving.modelFinished(at: 1)
            leaving.pause(at: 1 + quiet)
            leaving.pause(at: 40)
            XCTAssertEqual(leaving.isUnsettled(at: 60), unsettled)
        }
        var leaving = LiveLeaveTaking()
        leaving.asks(at: 0)
        leaving.handedOver("a", at: 1)
        leaving.modelFinished(at: 2)
        leaving.start(at: 3)
        XCTAssertFalse(leaving.isDue(at: 17), "the answer is still to come")
        leaving.told("a", at: 10)
        leaving.modelFinished(at: 12)
        XCTAssertTrue(leaving.isDue(at: 15))
    }

    /// The wait the iPhone's and the Watch's GPT-Live calls share.
    func testHandoffsMadeOnAHangUpWaitForTheRestOfTheWords() {
        let phrases = ["goodbye"]
        var held = LiveHeldHandoffs()
        XCTAssertFalse(held.hold(id: "a", text: "Check it", open: "Check the weather", endPhrases: phrases, at: 0))
        XCTAssertFalse(held.hold(id: "a", text: "", open: "Hang up", endPhrases: phrases, at: 0), "no text: the turn is already closed")
        XCTAssertFalse(held.hold(id: "a", text: "End call:", open: "Hang up", endPhrases: phrases, at: 0), "the model's own word for it")
        XCTAssertFalse(held.hold(id: "a", text: "Laundry.", open: "Hang up", endPhrases: [], at: 0), "ending by voice is off")
        XCTAssertFalse(held.hold(id: "a", text: "End the call", open: " ", endPhrases: phrases, at: 0))
        XCTAssertTrue(held.isEmpty)

        XCTAssertTrue(held.hold(id: "a", text: "The user is done.", open: "Hang", endPhrases: phrases, at: 10))
        XCTAssertTrue(held.hold(id: "b", text: "", open: "Hang up the laundry", endPhrases: phrases, at: 12), "another joins, text or not")
        XCTAssertFalse(held.isDue(at: 12.9))
        XCTAssertTrue(held.isDue(at: 13), "from the first, however many follow")
        XCTAssertEqual(held.take().map { $0.id }, ["a", "b"])
        XCTAssertTrue(held.isEmpty)
        XCTAssertFalse(held.isDue(at: 99))
    }

    func testSpokenCommandMatchingHandlesConfiguredPhrasesWithCourtesies() {
        XCTAssertTrue(VoiceSpokenCommands.matchesSpokenCommand("Okay, bye.", phrases: ["okay bye"]))
        XCTAssertTrue(VoiceSpokenCommands.matchesSpokenCommand("Bye.", phrases: ["okay bye"]))
        XCTAssertFalse(VoiceSpokenCommands.matchesSpokenCommand("Okay.", phrases: ["okay bye"]))
    }

    func testUtteranceCasePunctuationAndWhitespaceNormalizeToMatch() {
        let phrases = ["goodbye"]
        XCTAssertTrue(VoiceSpokenCommands.matches("Goodbye.", phrases: phrases))
        XCTAssertTrue(VoiceSpokenCommands.matches(" GOODBYE ", phrases: phrases))
        XCTAssertTrue(VoiceSpokenCommands.matches("goodbye", phrases: phrases))
        XCTAssertTrue(VoiceSpokenCommands.matches("Goodbye!!!", phrases: phrases))
    }

    func testConfiguredPhrasesAreNormalizedBeforeMatching() {
        let phrases = ["  Goodbye!  ", "BYE"]
        XCTAssertTrue(VoiceSpokenCommands.matches("Goodbye.", phrases: phrases))
        XCTAssertTrue(VoiceSpokenCommands.matches("bye", phrases: phrases))
    }

    func testApostropheVariantsMatchAcrossUtteranceAndPhrase() {
        // The default phrase uses U+0027; ASR often emits U+2019.
        XCTAssertTrue(VoiceSpokenCommands.matches("that's all", phrases: ["that's all"]))
        XCTAssertTrue(VoiceSpokenCommands.matches("that’s all", phrases: ["that's all"]))
        XCTAssertTrue(VoiceSpokenCommands.matches("that's all.", phrases: ["that’s all"]))
        XCTAssertTrue(VoiceSpokenCommands.matches("That’s All!", phrases: ["  that's all  "]))
        XCTAssertFalse(VoiceSpokenCommands.matches("that's all folks", phrases: ["that's all"]))
    }

    func testSubstringUtterancesNeverMatch() {
        XCTAssertTrue(VoiceSpokenCommands.matches("goodbye", phrases: ["goodbye"]))
        XCTAssertFalse(VoiceSpokenCommands.matches("I said goodbye to them", phrases: ["goodbye"]))
        XCTAssertFalse(
            VoiceSpokenCommands.matches("can you stop talking about that", phrases: ["stop", "stop talking"])
        )
    }

    func testEmptyCanonicalUtteranceNeverMatches() {
        XCTAssertFalse(VoiceSpokenCommands.matches("...", phrases: ["!!!"]))
        XCTAssertFalse(VoiceSpokenCommands.matches("   ", phrases: ["stop"]))
    }

    func testCanonicalizedPhraseListTrimsDropsBlanksAndDedupesCaseInsensitively() {
        let canonical = VoiceSpokenCommands.canonicalizedPhraseList(
            ["  Stop ", "", "STOP", "be quiet", "   ", "stop!"]
        )
        XCTAssertEqual(canonical, ["Stop", "be quiet"])
    }

    func testCanonicalizedPhraseListProducesPairwiseDistinctEntries() {
        // The phrase-list editor renders rows with value identity, so the
        // seeded representation must never contain duplicate raw strings —
        // including when it seeds from a legacy blob written before
        // canonicalization existed.
        let canonical = VoiceSpokenCommands.canonicalizedPhraseList(
            ["Stop", "stop", "STOP ", "be quiet", "be quiet.", "", "  ", "halt!"]
        )
        // Display form is the first occurrence, whitespace-trimmed only;
        // "halt!" still matches "halt" at runtime via canonicalization.
        XCTAssertEqual(canonical, ["Stop", "be quiet", "halt!"])
        XCTAssertEqual(Set(canonical).count, canonical.count)
    }

    func testEmptyListDisablesMatchingEntirely() {
        XCTAssertFalse(VoiceSpokenCommands.matches("stop", phrases: []))
        XCTAssertFalse(VoiceSpokenCommands.matches("goodbye", phrases: []))
    }
}

// MARK: - Multilingual built-in commands

@MainActor
final class VoiceSpokenMultilingualCommandTests: XCTestCase {
    private var defaults: [String] { VoiceSpokenCommands.legacyStopPhrases }
    private var endDefaults: [String] { VoiceSpokenCommands.legacyEndConversationPhrases }

    /// The Chinese commands in a given list match whatever the selected App
    /// Language: matching a list never consults the UI locale.
    func testChineseEndConversationCommandsMatchExactly() {
        XCTAssertTrue(VoiceSpokenCommands.matches("再见", phrases: endDefaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("结束对话", phrases: endDefaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("拜拜", phrases: endDefaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("就这样吧", phrases: endDefaults))
    }

    func testChineseEndConversationCanonicalizesTrailingPunctuation() {
        // ASR commonly emits the full stop as part of the utterance; the
        // canonicalizer strips leading/trailing punctuation, so「再见。」
        // still matches exactly.
        XCTAssertTrue(VoiceSpokenCommands.matches("再见。", phrases: endDefaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("再见！", phrases: endDefaults))
        XCTAssertTrue(VoiceSpokenCommands.matches(" 拜拜。 ", phrases: endDefaults))
    }

    func testChineseStopCommandsMatchExactly() {
        XCTAssertTrue(VoiceSpokenCommands.matches("停止", phrases: defaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("别说了", phrases: defaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("不要说了", phrases: defaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("停止。", phrases: defaults))
    }

    func testEmbeddedChinesePhrasesNeverMatch() {
        // Exact whole-utterance semantics — no substring or fuzzy matching.
        XCTAssertFalse(VoiceSpokenCommands.matches("我跟他说再见了", phrases: endDefaults))
        XCTAssertFalse(VoiceSpokenCommands.matches("不要停止这个任务", phrases: defaults))
        XCTAssertFalse(VoiceSpokenCommands.matches("别说了吗", phrases: defaults))
        XCTAssertFalse(VoiceSpokenCommands.matches("我想停止", phrases: defaults))
    }

    func testEnglishCommandsStillMatchWithMultilingualDefaults() {
        XCTAssertTrue(VoiceSpokenCommands.matches("stop", phrases: defaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("Stop.", phrases: defaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("stop talking", phrases: defaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("be quiet", phrases: defaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("goodbye", phrases: endDefaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("Goodbye.", phrases: endDefaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("bye", phrases: endDefaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("end conversation", phrases: endDefaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("that's all", phrases: endDefaults))
        XCTAssertTrue(VoiceSpokenCommands.matches("that’s all.", phrases: endDefaults))
    }

    func testRecognitionIsLanguageIndependentOfAppLanguageSelection() {
        // Command matching consults only the phrase lists, never the App
        // Language selection — pin that by actually changing the persisted
        // selection between matches (restored in defer).
        let standardDefaults = UserDefaults.standard
        defer { standardDefaults.removeObject(forKey: AppLanguageStore.defaultsKey) }
        for language in AppLanguage.selectable {
            standardDefaults.set(language.rawValue, forKey: AppLanguageStore.defaultsKey)
            XCTAssertEqual(AppLanguage.current, language)
            XCTAssertTrue(VoiceSpokenCommands.matches("停止", phrases: defaults),
                          "Stop must match under \(language)")
            XCTAssertTrue(VoiceSpokenCommands.matches("再见", phrases: endDefaults),
                          "End Conversation must match under \(language)")
            XCTAssertTrue(VoiceSpokenCommands.matches("stop", phrases: defaults),
                          "English Stop must match under \(language)")
        }
    }

    // MARK: - Persistence migration for extended built-ins

    func testStoredOriginalDefaultListFollowsTheAppLanguage() throws {
        let data = try XCTUnwrap(
            #"{"spokenStopPhrases":["stop","stop talking","be quiet"],"spokenEndConversationPhrases":["goodbye","bye","end conversation","that's all"]}"#
                .data(using: .utf8)
        )
        let preferences = try JSONDecoder().decode(VoiceProfilePreferences.self, from: data)
        XCTAssertNil(preferences.spokenStopPhrases)
        XCTAssertNil(preferences.spokenEndConversationPhrases)
    }

    func testStoredEnglishAndChineseBuiltInsFollowTheAppLanguage() throws {
        // The lists every profile carried before built-ins followed the app
        // language: the mix of English and Chinese.
        let data = try XCTUnwrap(
            #"{"spokenStopPhrases":["stop","stop talking","be quiet","停止","别说了","不要说了"],"spokenEndConversationPhrases":["goodbye","bye","end conversation","that's all","再见","拜拜","结束对话","就这样吧"]}"#
                .data(using: .utf8)
        )
        let preferences = try JSONDecoder().decode(VoiceProfilePreferences.self, from: data)
        XCTAssertNil(preferences.spokenStopPhrases)
        XCTAssertNil(preferences.spokenEndConversationPhrases)
    }

    func testFollowingTheAppLanguageIsNotWrittenBack() throws {
        let encoded = try JSONEncoder().encode(VoiceProfilePreferences())
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(object["spokenStopPhrases"])
        XCTAssertNil(object["spokenEndConversationPhrases"])
    }

    func testCustomizedStoredListsArePreservedUntouched() throws {
        let data = try XCTUnwrap(
            #"{"spokenStopPhrases":["stop","halt","停止"],"spokenEndConversationPhrases":["再见"]}"#
                .data(using: .utf8)
        )
        let preferences = try JSONDecoder().decode(VoiceProfilePreferences.self, from: data)
        XCTAssertEqual(preferences.spokenStopPhrases, ["stop", "halt", "停止"])
        XCTAssertEqual(preferences.spokenEndConversationPhrases, ["再见"])
    }

    func testStoredListMissingABuiltInIsNotMigrated() throws {
        // A list that merely overlaps an old default (the user deleted
        // "be quiet") must not be "fixed" — deliberate removals stick.
        let data = try XCTUnwrap(
            #"{"spokenStopPhrases":["stop","stop talking"]}"#.data(using: .utf8)
        )
        let preferences = try JSONDecoder().decode(VoiceProfilePreferences.self, from: data)
        XCTAssertEqual(preferences.spokenStopPhrases, ["stop", "stop talking"])
    }

    func testEmptyStoredListsStayEmpty() throws {
        let data = try XCTUnwrap(
            #"{"spokenStopPhrases":[],"spokenEndConversationPhrases":[]}"#.data(using: .utf8)
        )
        let preferences = try JSONDecoder().decode(VoiceProfilePreferences.self, from: data)
        XCTAssertEqual(preferences.spokenStopPhrases, [])
        XCTAssertEqual(preferences.spokenEndConversationPhrases, [])
    }

    func testMigrationCanonicalizesBeforeComparing() {
        // Case/apostrophe/whitespace variants of the original defaults are
        // still "never customized".
        let stopLegacy = [VoiceSpokenCommands.previousDefaultStopPhrases, VoiceSpokenCommands.legacyStopPhrases]
        let endLegacy = [VoiceSpokenCommands.previousDefaultEndConversationPhrases, VoiceSpokenCommands.legacyEndConversationPhrases]
        XCTAssertTrue(VoiceSpokenCommands.isUncustomized([" Stop ", "Stop Talking", "be quiet"], legacy: stopLegacy))
        XCTAssertTrue(VoiceSpokenCommands.isUncustomized(["that’s all", "Bye.", "Goodbye!", "END CONVERSATION"], legacy: endLegacy))
        XCTAssertFalse(VoiceSpokenCommands.isUncustomized(["stop", "stop talking", "be quiet", "halt"], legacy: stopLegacy))
        XCTAssertFalse(VoiceSpokenCommands.isUncustomized([], legacy: stopLegacy), "an emptied list is a choice")
    }

    func testAnEditThatLeavesTheBuiltInsFollowsTheAppLanguage() {
        let builtIns = ["stop", "stop talking", "be quiet"]
        XCTAssertNil(VoiceSpokenCommands.storedPhrases(["be quiet", " Stop", "stop talking"], builtIns: builtIns))
        XCTAssertEqual(VoiceSpokenCommands.storedPhrases(["stop", "halt"], builtIns: builtIns), ["stop", "halt"])
        XCTAssertEqual(VoiceSpokenCommands.storedPhrases([], builtIns: builtIns), [])
    }
}

// MARK: - Controller runtime behavior

@MainActor
final class VoiceConversationSpokenEndCommandTests: XCTestCase {
    func testEndConversationPhraseIsConsumedAndClosesThroughClosePath() async {
        let (controller, capture, gateway, spy, flags) = makeController(transcript: "Goodbye.")
        controller.setProfilePreferences(preferences(endConversation: ["goodbye"]))
        await driveUtterance(controller)
        await flags.endConversations.waitUntil(1)
        await flags.interrupts.waitUntil(1)
        // Positive fence: both seams ran and the Close settled the controller,
        // so the "must not relisten" absence below is decided by the close path
        // rather than by a settle window.
        let settled = await controller.waitForState(.idle)
        XCTAssertTrue(settled, "the Close teardown must settle the controller")

        XCTAssertEqual(flags.endConversations.value, 1, "the Close teardown seam must be requested exactly once")
        XCTAssertEqual(gateway.transcriptionCount, 1)
        XCTAssertEqual(spy.texts, [], "the command must never be submitted to Hermes")
        XCTAssertEqual(flags.interrupts.value, 1, "an active Hermes turn is cancelled through the same seam as Stop")
        XCTAssertFalse(controller.hasLiveVoiceSession, "the voice session must be fully closed")
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(capture.startCount, 1, "closing must not relisten")
        XCTAssertTrue(controller.conversationTranscript.isEmpty, "locally consumed commands create no transcript entry")
    }

    func testEndConversationFallbackStopsControllerWithoutCloseSeam() async {
        let (controller, capture, _, spy, flags) = makeController(transcript: "goodbye", wiresCloseSeam: false)
        controller.setProfilePreferences(preferences(endConversation: ["goodbye"]))
        await driveUtterance(controller)
        let stopped = await controller.waitForState(.idle)
        XCTAssertTrue(stopped, "without a Close seam the controller must still stop itself")

        XCTAssertEqual(flags.endConversations.value, 0)
        XCTAssertFalse(controller.hasLiveVoiceSession, "without a Close seam the controller must still stop itself")
        XCTAssertEqual(capture.startCount, 1)
    }

    func testEndConversationClosesWithContinuousConversationOn() async {
        let (controller, capture, _, spy, flags) = makeController(transcript: "goodbye")
        var preferences = preferences(endConversation: ["goodbye"])
        preferences.continuousConversation = true
        controller.setProfilePreferences(preferences)
        await driveUtterance(controller)
        await flags.endConversations.waitUntil(1)
        await flags.interrupts.waitUntil(1)
        // Positive fence: the Close seam ran and settled the controller, so
        // continuous mode cannot be resurrecting the session asynchronously.
        let settled = await controller.waitForState(.idle)
        XCTAssertTrue(settled, "the Close teardown must settle the controller")

        XCTAssertFalse(controller.hasLiveVoiceSession, "continuous ON must not resurrect the session")
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(capture.startCount, 1)
        XCTAssertEqual(flags.endConversations.value, 1)
    }

    func testEndConversationClosesWithContinuousConversationOff() async {
        let (controller, capture, _, spy, flags) = makeController(transcript: "goodbye")
        var preferences = preferences(endConversation: ["goodbye"])
        preferences.continuousConversation = false
        controller.setProfilePreferences(preferences)
        await driveUtterance(controller)
        await flags.endConversations.waitUntil(1)
        await flags.interrupts.waitUntil(1)
        // Positive fence: see the continuous-ON case above.
        let settled = await controller.waitForState(.idle)
        XCTAssertTrue(settled, "the Close teardown must settle the controller")

        XCTAssertFalse(controller.hasLiveVoiceSession)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(capture.startCount, 1)
        XCTAssertEqual(flags.endConversations.value, 1)
    }

    func testConflictPrecedenceEndConversationWinsOverStop() async {
        let (controller, capture, _, spy, flags) = makeController(transcript: "stop")
        var preferences = preferences(endConversation: ["stop"])
        preferences.spokenStopPhrases = ["stop"]
        controller.setProfilePreferences(preferences)
        await driveUtterance(controller)
        await flags.endConversations.waitUntil(1)
        await flags.interrupts.waitUntil(1)
        // Positive fence: the stronger action closed the session, which is the
        // deterministic signal that End won over Stop.
        let settled = await controller.waitForState(.idle)
        XCTAssertTrue(settled, "the Close teardown must settle the controller")

        XCTAssertEqual(flags.endConversations.value, 1, "the stronger action must be deterministic")
        XCTAssertFalse(controller.hasLiveVoiceSession, "end must close, not stop-and-relisten")
        XCTAssertEqual(flags.interrupts.value, 1)
        XCTAssertEqual(capture.startCount, 1)
    }

    func testConfiguredStopPhraseIsConsumedInterruptsAndRelistensEvenWithContinuousOff() async {
        let (controller, capture, gateway, spy, flags) = makeController(transcript: "Halt.")
        var preferences = preferences(endConversation: ["goodbye"])
        preferences.spokenStopPhrases = [" halt "]
        preferences.continuousConversation = false
        controller.setProfilePreferences(preferences)
        await driveUtterance(controller)
        await flags.interrupts.waitUntil(1)
        let relistened = await controller.waitForState(.listening)
        XCTAssertTrue(relistened, "stop reopened listening")

        XCTAssertEqual(gateway.transcriptionCount, 1)
        XCTAssertEqual(spy.texts, [])
        XCTAssertEqual(flags.interrupts.value, 1)
        XCTAssertEqual(controller.state, .listening, "Stop remains a recovery restart even with continuous OFF")
        XCTAssertEqual(capture.startCount, 2)
        XCTAssertTrue(controller.hasLiveVoiceSession)
        XCTAssertEqual(
            controller.conversationTranscript.last?.speaker, .user,
            "existing Stop transcript semantics are preserved"
        )
    }

    func testHeadsetBargeInThenGoodbyeEndsSessionWithoutStaleRelisten() async {
        let (controller, capture, gateway, spy, flags) = makeController(
            transcript: "Question",
            routePolicy: .fullDuplex
        )
        controller.setProfilePreferences(preferences(endConversation: ["goodbye"]))

        await driveToSpeaking(controller, gateway: gateway)
        gateway.transcript = "goodbye"
        let bargeInStart = Date()
        controller.ingestAudioLevel(0.5, at: bargeInStart)
        controller.ingestAudioLevel(0.5, at: bargeInStart.addingTimeInterval(0.31))
        await flags.interrupts.waitUntil(1)
        let relistened = await controller.waitForState(.listening)
        XCTAssertTrue(relistened, "full-duplex barge-in must reopen listening first")
        XCTAssertEqual(controller.state, .listening, "full-duplex barge-in must reopen listening first")
        let startsAfterBargeIn = capture.startCount

        await driveUtterance(controller, silentFinish: true)
        await flags.endConversations.waitUntil(1)
        await flags.interrupts.waitUntil(2)
        await drainPendingMainActorWork()

        XCTAssertFalse(controller.hasLiveVoiceSession)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(flags.interrupts.value, 2, "one barge-in interruption plus one End Conversation interruption")
        XCTAssertEqual(capture.startCount, startsAfterBargeIn, "no stale relisten after the session closed")
    }

    func testSpeakerSafeRouteStaysHalfDuplexDuringTTSWithCommandPhrasesConfigured() async {
        let (controller, capture, gateway, spy, flags) = makeController(
            transcript: "Question",
            routePolicy: .speakerSafeHalfDuplex
        )
        controller.setProfilePreferences(preferences(endConversation: ["goodbye"]))

        await driveToSpeaking(controller, gateway: gateway)
        gateway.transcript = "goodbye"
        XCTAssertTrue(controller.isPlaybackCaptureSuspended)

        // The suspended-capture gate rejects barge-in scheduling inline in
        // ingestAudioLevel, so the negative result is exact without settling.
        let leakStart = Date()
        controller.ingestAudioLevel(0.5, at: leakStart)
        controller.ingestAudioLevel(0.5, at: leakStart.addingTimeInterval(0.31))
        controller.ingestAudioLevel(0.5, at: leakStart.addingTimeInterval(0.62))

        XCTAssertEqual(controller.state, .speaking, "half-duplex playback must not open a command window")
        XCTAssertEqual(flags.endConversations.value, 0, "commands are recognized only on the transcription path")
        XCTAssertEqual(flags.interrupts.value, 0)
        XCTAssertEqual(capture.startCount, 1)
    }

    func testSpeakerSafeManualInterruptThenGoodbyeEndsSession() async {
        let (controller, capture, gateway, spy, flags) = makeController(
            transcript: "Question",
            routePolicy: .speakerSafeHalfDuplex
        )
        controller.setProfilePreferences(preferences(endConversation: ["goodbye"]))

        await driveToSpeaking(controller, gateway: gateway)
        gateway.transcript = "goodbye"
        await controller.interruptAssistantPlayback()
        XCTAssertEqual(controller.state, .listening)

        await driveUtterance(controller, silentFinish: true)
        await flags.endConversations.waitUntil(1)
        await flags.interrupts.waitUntil(2)

        XCTAssertFalse(controller.hasLiveVoiceSession)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(flags.interrupts.value, 2, "manual Interrupt plus End Conversation interruption")
        XCTAssertEqual(flags.endConversations.value, 1)
    }

    func testUserPauseSuppressesSpokenCommandRecognition() async {
        let (controller, capture, gateway, spy, flags) = makeController(transcript: "goodbye")
        controller.setProfilePreferences(preferences(endConversation: ["goodbye"]))
        controller.beginVoiceTurn(sessionID: "session")
        await controller.startListening()
        controller.pauseMicrophone()

        // Drain the capture pump so the paused-runtime rejection of all
        // three events is provably processed before the negative assertions.
        let start = Date()
        capture.emit(level: 0.4, at: start)
        capture.emit(level: 0.4, at: start.addingTimeInterval(0.4))
        capture.emit(level: 0, at: start.addingTimeInterval(1.4))
        await drainPendingMainActorWork()

        XCTAssertEqual(gateway.transcriptionCount, 0, "no transcription while the user paused the microphone")
        XCTAssertEqual(flags.endConversations.value, 0)
        XCTAssertEqual(spy.texts, [])
        XCTAssertTrue(controller.isMicrophonePaused)
        XCTAssertTrue(controller.hasLiveVoiceSession)
    }

    func testLateAssistantEventsAfterSpokenEndCannotRestartCaptureOrPlayback() async {
        let (controller, capture, _, spy, flags) = makeController(transcript: "goodbye")
        controller.setProfilePreferences(preferences(endConversation: ["goodbye"]))
        await driveUtterance(controller)
        await flags.endConversations.waitUntil(1)
        let startsAtClose = capture.startCount

        // The closed session rejects these synchronously (no awaited turn), so
        // the absences below are decided by these calls and need no drain.
        controller.receiveAssistantEvent(.started(sessionID: "session"))
        controller.receiveAssistantEvent(.delta(sessionID: "session", text: "late answer"))
        controller.receiveAssistantEvent(.completed(sessionID: "session", content: "late answer"))

        XCTAssertFalse(controller.hasLiveVoiceSession)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(capture.startCount, startsAtClose, "stale events must not reopen capture")
    }

    func testEmptyPhraseListsSubmitUtterancesNormally() async {
        let (controller, _, _, spy, flags) = makeController(transcript: "goodbye")
        var preferences = preferences(endConversation: [])
        preferences.spokenStopPhrases = []
        controller.setProfilePreferences(preferences)
        await driveUtterance(controller)
        await spy.waitUntilSubmitted(1)

        XCTAssertEqual(flags.endConversations.value, 0)
        XCTAssertEqual(spy.texts, ["goodbye"], "with both lists empty nothing is consumed locally")
        XCTAssertEqual(controller.state, .thinking)
        XCTAssertTrue(controller.hasLiveVoiceSession)
    }

    // MARK: fixtures

    @MainActor
    final class Flags {
        let interrupts = AwaitableCounter()
        let endConversations = AwaitableCounter()
    }

    /// Weak holder so the Close-seam closure (mirroring AppState
    /// closeVoiceConversation) can reach the controller after init.
    private final class ControllerBox {
        weak var controller: VoiceConversationController?
    }

    private func makeController(
        transcript: String,
        routePolicy: VoiceBargeInRoutePolicy? = nil,
        wiresCloseSeam: Bool = true
    ) -> (VoiceConversationController, MockCapture, MockGateway, SubmitSpy, Flags) {
        let capture = MockCapture(permissionGranted: true)
        let gateway = MockGateway(transcript: transcript, startsPlaybackOnOpen: true)
        let spy = SubmitSpy()
        let flags = Flags()
        let box = ControllerBox()
        // Explicitly typed locals: the combined init expression otherwise
        // blows up the Swift type checker (multiline + ternary closures).
        let routeProvider: (@MainActor () -> VoiceBargeInRoutePolicy)?
        if let routePolicy {
            routeProvider = { routePolicy }
        } else {
            routeProvider = nil
        }
        let submitAction: @MainActor (String) async -> Bool = { await spy.submit($0) }
        let interruptAction: @MainActor () async -> Bool = {
            // The End Conversation teardown cancels the utterance task that
            // called it; the Hermes interrupt must still run in an
            // uncancelled task (HermesClient.rpc throws CancellationError
            // for cancelled work, which would leave the turn alive).
            XCTAssertFalse(Task.isCancelled)
            flags.interrupts.increment()
            return true
        }
        let endAction: (@MainActor () -> Void)?
        if wiresCloseSeam {
            endAction = {
                flags.endConversations.increment()
                box.controller?.endVoiceSession()
            }
        } else {
            endAction = nil
        }
        let controller = VoiceConversationController(
            capture: capture,
            playback: MockPlayback(),
            gateway: gateway,
            routePolicyProvider: routeProvider,
            submit: submitAction,
            interrupt: interruptAction,
            onEndConversation: endAction
        )
        box.controller = controller
        return (controller, capture, gateway, spy, flags)
    }

    private func preferences(endConversation: [String]) -> VoiceProfilePreferences {
        var preferences = VoiceProfilePreferences()
        preferences.spokenEndConversationPhrases = endConversation
        return preferences
    }

    /// Drives one complete listening -> transcription cycle through the VAD
    /// finish path (the same deterministic pattern the existing suites use).
    /// `silentFinish` skips arming a fresh turn for callers whose capture is
    /// already live (post barge-in / manual Interrupt). This does NOT wait --
    /// each caller awaits the semantic completion of the utterance it drove
    /// (end-conversation teardown, stop relisten, or submission).
    private func driveUtterance(_ controller: VoiceConversationController, silentFinish: Bool = false) async {
        if !silentFinish {
            controller.beginVoiceTurn(sessionID: "session")
            await controller.startListening()
        }
        let start = Date()
        controller.ingestAudioLevel(0.1, at: start)
        controller.ingestAudioLevel(0, at: start.addingTimeInterval(1.3))
    }

    private func driveToSpeaking(_ controller: VoiceConversationController, gateway: MockGateway) async {
        controller.beginVoiceTurn(sessionID: "session")
        await controller.startListening()
        let utteranceStart = Date()
        controller.ingestAudioLevel(0.1, at: utteranceStart)
        controller.ingestAudioLevel(0, at: utteranceStart.addingTimeInterval(1.3))
        await gateway.waitUntilTranscriptionStarted()
        XCTAssertEqual(controller.state, .thinking)
        controller.receiveAssistantEvent(.started(sessionID: "session"))
        controller.receiveAssistantEvent(.delta(sessionID: "session", text: "Answer."))
        let speaking = await controller.waitForState(.speaking)
        XCTAssertTrue(speaking, "the assistant reply is audible")
        XCTAssertEqual(controller.state, .speaking)
    }
}

// MARK: - Voice doubles

// The voice doubles (MockCapture/MockPlayback/MockGateway, SubmitSpy) live in
// VoiceTestSupport.swift, shared with the other Voice/CarPlay/AppState suites.
// MARK: - AppState persistence

@MainActor
final class AppStateVoiceSpokenPhraseTests: XCTestCase {
    func testSetSpokenStopPhrasesPersistsWithoutClobberingUnrelatedFields() throws {
        let (appState, defaults, suite) = makeAppState(profile: "default")
        defer { defaults.removePersistentDomain(forName: suite) }

        var seed = VoiceProfilePreferences()
        seed.outputMuted = true
        seed.continuousConversation = false
        seed.continueWakeConversation = true
        seed.spokenStopPhrases = ["halt"]
        seed.spokenEndConversationPhrases = ["bye"]
        seed.transcriptionMode = .appleOnDevice
        savePreferences(seed, defaults: defaults, profile: "default", gateway: "https://example.com")

        appState.setSpokenStopPhrases(["Halt", " stop ", "HALT", "  "])

        let loaded = try loadPreferences(defaults: defaults, profile: "default", gateway: "https://example.com")
        XCTAssertEqual(loaded.spokenStopPhrases, ["Halt", "stop"], "entries canonicalize: trimmed, de-duplicated, blanks dropped")
        XCTAssertEqual(loaded.spokenEndConversationPhrases, ["bye"], "the other list must be untouched")
        XCTAssertTrue(loaded.outputMuted)
        XCTAssertFalse(loaded.continuousConversation)
        XCTAssertTrue(loaded.continueWakeConversation)
        XCTAssertEqual(loaded.resolvedTranscriptionMode, .appleOnDevice)
        XCTAssertEqual(
            appState.voiceConversationController.activePreferences.spokenStopPhrases, ["Halt", "stop"],
            "the live controller is reapplied"
        )
    }

    func testSetSpokenEndConversationPhrasesPersistsWithoutClobberingUnrelatedFields() throws {
        let (appState, defaults, suite) = makeAppState(profile: "default")
        defer { defaults.removePersistentDomain(forName: suite) }

        var seed = VoiceProfilePreferences()
        seed.outputMuted = false
        seed.spokenStopPhrases = ["stop"]
        seed.spokenEndConversationPhrases = ["goodbye"]
        savePreferences(seed, defaults: defaults, profile: "default", gateway: "https://example.com")

        appState.setSpokenEndConversationPhrases(["See ya", " goodbye ", "SEE YA", ""])

        let loaded = try loadPreferences(defaults: defaults, profile: "default", gateway: "https://example.com")
        XCTAssertEqual(loaded.spokenEndConversationPhrases, ["See ya", "goodbye"])
        XCTAssertEqual(loaded.spokenStopPhrases, ["stop"])
        XCTAssertFalse(loaded.outputMuted)
        XCTAssertTrue(loaded.continuousConversation)
    }

    func testSavingTheBuiltInsGoesBackToFollowingTheAppLanguage() throws {
        let (appState, defaults, suite) = makeAppState(profile: "default")
        defer { defaults.removePersistentDomain(forName: suite) }

        var seed = VoiceProfilePreferences()
        seed.spokenStopPhrases = ["halt"]
        seed.spokenEndConversationPhrases = ["see ya"]
        savePreferences(seed, defaults: defaults, profile: "default", gateway: "https://example.com")

        appState.setSpokenStopPhrases(VoiceSpokenCommandDefaults.stopPhrases)
        appState.setSpokenEndConversationPhrases(VoiceSpokenCommandDefaults.endConversationPhrases)

        let loaded = try loadPreferences(defaults: defaults, profile: "default", gateway: "https://example.com")
        XCTAssertNil(loaded.spokenStopPhrases)
        XCTAssertNil(loaded.spokenEndConversationPhrases)
        XCTAssertEqual(loaded.resolvedSpokenStopPhrases, VoiceSpokenCommandDefaults.stopPhrases)
    }

    func testSpokenPhraseEditsAreProfileScoped() throws {
        let (appState, defaults, suite) = makeAppState(profile: "alpha")
        defer { defaults.removePersistentDomain(forName: suite) }

        var alpha = VoiceProfilePreferences()
        alpha.spokenStopPhrases = ["alpha-stop"]
        alpha.spokenEndConversationPhrases = ["alpha-bye"]
        savePreferences(alpha, defaults: defaults, profile: "alpha", gateway: "https://example.com")

        var beta = VoiceProfilePreferences()
        beta.spokenStopPhrases = ["beta-stop"]
        beta.spokenEndConversationPhrases = ["beta-bye"]
        savePreferences(beta, defaults: defaults, profile: "beta", gateway: "https://example.com")

        XCTAssertEqual(appState.activeProfile, "alpha")
        appState.setSpokenStopPhrases(["new-alpha-stop"])
        appState.setSpokenEndConversationPhrases(["new-alpha-bye"])

        let loadedAlpha = try loadPreferences(defaults: defaults, profile: "alpha", gateway: "https://example.com")
        XCTAssertEqual(loadedAlpha.spokenStopPhrases, ["new-alpha-stop"])
        XCTAssertEqual(loadedAlpha.spokenEndConversationPhrases, ["new-alpha-bye"])
        let loadedBeta = try loadPreferences(defaults: defaults, profile: "beta", gateway: "https://example.com")
        XCTAssertEqual(loadedBeta.spokenStopPhrases, ["beta-stop"])
        XCTAssertEqual(loadedBeta.spokenEndConversationPhrases, ["beta-bye"])

        appState.setActiveProfileForTesting("beta")
        appState.setSpokenStopPhrases(["new-beta-stop"])
        let reloadedAlpha = try loadPreferences(defaults: defaults, profile: "alpha", gateway: "https://example.com")
        let reloadedBeta = try loadPreferences(defaults: defaults, profile: "beta", gateway: "https://example.com")
        XCTAssertEqual(reloadedAlpha.spokenStopPhrases, ["new-alpha-stop"])
        XCTAssertEqual(reloadedBeta.spokenStopPhrases, ["new-beta-stop"])
    }

    func testPhraseEditPreservesLiveMuteOnlyWithLiveSession() throws {
        let (appState, defaults, suite) = makeAppState(profile: "default")
        defer { defaults.removePersistentDomain(forName: suite) }

        var seed = VoiceProfilePreferences()
        seed.outputMuted = false
        savePreferences(seed, defaults: defaults, profile: "default", gateway: "https://example.com")

        // Live Voice session muted in memory only (PR #159 semantics).
        appState.voiceConversationController.beginVoiceTurn(sessionID: "live-session")
        appState.voiceConversationController.setOutputMuted(true)

        appState.setSpokenStopPhrases(["quiet"])

        let loaded = try loadPreferences(defaults: defaults, profile: "default", gateway: "https://example.com")
        XCTAssertTrue(loaded.outputMuted, "live mute must be persisted so the reapplied blob cannot regress")
        XCTAssertEqual(loaded.spokenStopPhrases, ["quiet"])
    }

    func testPhraseEditDoesNotCopyStaleControllerMuteWithoutLiveSession() throws {
        let (appState, defaults, suite) = makeAppState(profile: "beta")
        defer { defaults.removePersistentDomain(forName: suite) }

        var alpha = VoiceProfilePreferences()
        alpha.outputMuted = true
        savePreferences(alpha, defaults: defaults, profile: "alpha", gateway: "https://example.com")
        var beta = VoiceProfilePreferences()
        beta.outputMuted = false
        savePreferences(beta, defaults: defaults, profile: "beta", gateway: "https://example.com")

        // Controller still holds profile A's mute after a profile switch
        // before refreshVoiceCapabilities resyncs. No live session.
        appState.voiceConversationController.setProfilePreferences(alpha)
        appState.voiceConversationController.setOutputMuted(true)
        XCTAssertFalse(appState.voiceConversationController.hasLiveVoiceSession)
        XCTAssertEqual(appState.activeProfile, "beta")

        appState.setSpokenStopPhrases(["beta-quiet"])

        let loadedBeta = try loadPreferences(defaults: defaults, profile: "beta", gateway: "https://example.com")
        XCTAssertEqual(loadedBeta.spokenStopPhrases, ["beta-quiet"])
        XCTAssertFalse(loadedBeta.outputMuted, "stale controller mute must not overwrite B's persisted value")
    }

    func testSpokenPhraseEditsDoNotPersistWhileDisconnected() {
        let (appState, defaults, suite) = makeAppState(profile: "default")
        defer { defaults.removePersistentDomain(forName: suite) }
        appState.connection = nil
        appState.isConnected = false

        appState.setSpokenStopPhrases(["quiet"])
        appState.setSpokenEndConversationPhrases(["bye"])

        XCTAssertNil(
            defaults.data(forKey: "conduit.voice.preferences.v1.disconnected.default"),
            "disconnected phrase edits must not write the orphaned gateway namespace"
        )
    }

    func testEmptyEndConversationListRoundTripsAsEmpty() throws {
        let (appState, defaults, suite) = makeAppState(profile: "default")
        defer { defaults.removePersistentDomain(forName: suite) }

        appState.setSpokenEndConversationPhrases([])

        let loaded = try loadPreferences(defaults: defaults, profile: "default", gateway: "https://example.com")
        XCTAssertEqual(
            loaded.spokenEndConversationPhrases, [],
            "an intentionally emptied list must not silently grow the defaults back"
        )
    }

    // MARK: fixtures

    private func makeAppState(profile: String) -> (AppState, UserDefaults, String) {
        let suite = "AppStateVoiceSpokenPhraseTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            fatalError("Failed to create test UserDefaults suite")
        }
        defaults.set(profile, forKey: "conduit.activeProfile")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        appState.isConnected = true
        appState.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: "https://example.com"),
            snapshot: VoiceCapabilitySnapshot(
                isGatewayConnected: true,
                supportsTranscription: true,
                supportsSpeech: true,
                unavailableReason: nil
            ),
            isVoiceEnabled: true
        )
        appState.voiceCapabilityRequesterForTesting = ImmediateVoiceConfigRequester()
        return (appState, defaults, suite)
    }

    private func preferencesKey(profile: String, gateway: String) -> String {
        "conduit.voice.preferences.v1.\(gateway.lowercased()).\(profile)"
    }

    private func savePreferences(
        _ preferences: VoiceProfilePreferences,
        defaults: UserDefaults,
        profile: String,
        gateway: String
    ) {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        defaults.set(data, forKey: preferencesKey(profile: profile, gateway: gateway))
    }

    private func loadPreferences(
        defaults: UserDefaults,
        profile: String,
        gateway: String
    ) throws -> VoiceProfilePreferences {
        let data = try XCTUnwrap(defaults.data(forKey: preferencesKey(profile: profile, gateway: gateway)))
        return try JSONDecoder().decode(VoiceProfilePreferences.self, from: data)
    }
}

