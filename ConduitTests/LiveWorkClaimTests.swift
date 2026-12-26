import XCTest
@testable import Conduit

/// Issue 5324: a live voice said "I've created the note" and called nothing.
/// Mirrors the desktop's test/liveWorkClaim.test.ts: keep the lists the same.
final class LiveWorkClaimTests: XCTestCase {
    private let late = LiveWorkClaim.grace + 0.001

    private func asked(_ text: String = "Create a note with the dimensions") -> LiveWorkClaim {
        var claim = LiveWorkClaim()
        claim.heard(text, at: 10)
        return claim
    }

    func testWhatClaimsWork() {
        let claims = [
            "I've created the Obsidian note with those dimensions.",
            "Got it, I'll update it.",
            "I've updated the note with the height, you can find it in Obsidian.",
            "I\u{2019}ve saved that.",
            "Okay, I just added that to the list.",
            "Great. I've gone ahead and sent the message.",
            "I've made the change.",
            "The project note has been updated.",
            "All done.",
            "Sure, I'll add that to the note.",
            "I'll make a note of that.",
            "I've written the note.",
            "I'll write that down.",
            "I've created the note. Anything else?",
            "Got it, I'll update it. Anything else?",
            "I've created the note, if you still want it.",
            "I've created the note. I haven't added the chart yet.",
            "I've added a song to the playlist.",
            "I've created a song list.",
            "I've created the note. I haven't heard back from Hermes yet.",
            "I've added it. I haven't added the chart yet.",
            "Okay, sure, great, right, I'll update the project note with the new height.",
        ]
        for text in claims { XCTAssertTrue(LiveWorkClaim.claimsWork(text), text) }
        let notClaims = [
            "Shall I create the note?",
            "I'll send it to Alex. Is that right?",
            "I've created the note. Actually, I haven't done that yet.",
            "I've created the note. Sorry, the note hasn't been created yet.",
            "I changed the subject.",
            "I've written a joke for you: why did the chicken cross the road.",
            "I'll write you a poem.",
            "I've created a joke for you.",
            "Sure, I'll create a short story.",
            "I haven't created the note yet.",
            "I can't say I've sent it.",
            "I'll create it once you say yes.",
            "I'll update it if you like.",
            "I've changed my mind about that one.",
            "I've added up the numbers: forty two.",
            "Let me move on to the next question.",
            "The law was changed in 2020.",
            "I made a mistake there, sorry.",
            "I'll add that the weather there tends to turn in October, so a coat is a good idea.",
            "Sure.",
            "",
        ]
        for text in notClaims { XCTAssertFalse(LiveWorkClaim.claimsWork(text), text) }
    }

    func testARequestIsToldFromThanksQuestionsAndWordsThatCallItOff() {
        let work = [
            "Create a note with the dimensions",
            "Can you add the height?",
            "Forty centimetres high",
            "Yes, go ahead",
            "What's the weather? Send the forecast to Alex.",
            "Never mind that, create a list instead",
            "Don't forget to add milk",
        ]
        for text in work { XCTAssertEqual(LiveWorkClaim.wants(text), .work, text) }
        let nothing = [
            "Thanks!",
            "Okay, great.",
            "Did you create the note?",
            "So is it done?",
            "Uh, is it done?",
            "What's on it?",
            "Is it done? I can't see it.",
            " ",
        ]
        for text in nothing { XCTAssertEqual(LiveWorkClaim.wants(text), .nothing, text) }
        let calledOff = [
            "Never mind",
            "Actually, never mind.",
            "Forget it",
            "Don't send it",
            "No, cancel that",
        ]
        for text in calledOff { XCTAssertEqual(LiveWorkClaim.wants(text), .calledOff, text) }
        for text in ["Yes, approve it", "Send it", "Yes", "The second one"] {
            XCTAssertEqual(LiveWorkClaim.wants(text, answering: true), .nothing, text)
        }
        for text in ["Create a note with the dimensions", "Yes, and add milk to the list"] {
            XCTAssertEqual(LiveWorkClaim.wants(text, answering: true), .work, text)
        }
    }

    func testALookupIsKnownFromWorkByItsMarker() {
        for text in ["Look up: weather in Boston", "Find chat: the trip", "Find the chat: the trip", "Open chat 2"] {
            XCTAssertTrue(LiveWorkClaim.isLookup(delegation: text), text)
        }
        for text in ["Create the note", "Job 2: make it blue", "Read back:", ""] {
            XCTAssertFalse(LiveWorkClaim.isLookup(delegation: text), text)
        }
    }

    func testAClaimWithNothingBehindItIsToldOnceAfterTheGrace() {
        var claim = asked()
        claim.said("I've created the note.", at: 11)
        XCTAssertTrue(claim.isWaiting)
        XCTAssertFalse(claim.take(at: 12), "the voice may still make the call")
        XCTAssertTrue(claim.take(at: 11 + late))
        XCTAssertFalse(claim.isWaiting)
        claim.said("I've created the note.", at: 61)
        XCTAssertFalse(claim.take(at: 61 + late), "once per request")
    }

    func testWorkHandedOverBeforeOrAfterTheWordsIsNoFalseClaim() {
        var before = asked()
        before.acted(tool: "start_job", at: 10.5)
        before.said("I'll create it.", at: 11)
        XCTAssertFalse(before.take(at: 11 + late))
        var after = asked()
        after.said("I'll create it.", at: 11)
        after.acted(tool: "start_job", at: 13)
        XCTAssertFalse(after.take(at: 11 + late))
    }

    func testALookupIsNotTheWorkButAReplyOrTheJobListCanSayItWasDone() {
        var looked = asked()
        looked.acted(tool: "recall_memory", at: 10.5)
        looked.said("I've created the note.", at: 11)
        XCTAssertTrue(looked.take(at: 11 + late))
        for tool in ["read_last_reply", "list_jobs", "read_chat"] {
            var read = asked("Read me the last reply")
            read.acted(tool: tool, at: 10.5)
            read.said("I've created the note.", at: 11)
            XCTAssertFalse(read.take(at: 11 + late), tool)
        }
    }

    func testACorrectionRightAfterTheCallIsOwed() {
        var claim = asked()
        claim.acted(tool: "start_job", at: 11)
        claim.heard("Make it forty centimetres high", at: 12)
        claim.said("Got it, I'll update it.", at: 13)
        XCTAssertTrue(claim.take(at: 13 + late))
        // Nor does a second call for the same request take the words after it.
        var twice = asked()
        twice.acted(tool: "start_job", at: 11)
        twice.acted(tool: "list_jobs", at: 11.5)
        twice.heard("Make it blue", at: 12)
        twice.said("Got it, I'll change it.", at: 13)
        XCTAssertTrue(twice.take(at: 13 + late))
    }

    func testWordsTranscribedAfterTheCallThatTookThemOweNothing() {
        var claim = LiveWorkClaim()
        claim.acted(tool: "start_job", at: 10)
        claim.heard("Create", at: 11)
        claim.heard("Create a note", at: 11.5, more: true)
        claim.said("I'll create it.", at: 12)
        XCTAssertFalse(claim.take(at: 12 + late))
    }

    func testTheReplyThatTellsAResultIsLeftAloneAndTheClaimThatWaitedIsKept() {
        var claim = asked()
        claim.told(at: 10.5)
        claim.said("I've created the other note.", at: 11)
        XCTAssertFalse(claim.take(at: 11 + late))
        claim.said("I've created the note.", at: 20)
        claim.told(at: 21)
        claim.said("The other job is done too.", at: 22)
        XCTAssertTrue(claim.take(at: 22 + late))
    }

    func testTheReplyToARequestMadeAfterAnUnansweredUpdateIsRead() {
        var claim = LiveWorkClaim()
        claim.told(at: 5)
        claim.heard("Create a note", at: 10)
        claim.said("I've created the note.", at: 11)
        XCTAssertTrue(claim.take(at: 11 + late))
        // Thanks for that update is no request: the reply may still be about it.
        var thanked = asked()
        thanked.told(at: 10.5)
        thanked.heard("Thanks!", at: 11)
        thanked.said("I've created the other note.", at: 12)
        XCTAssertFalse(thanked.take(at: 12 + late))
    }

    func testAReadOfThePhoneIsNotTheWorkWhicheverKind() {
        for tool in ["phone_add", "phone_alarm", "maps", "present_confirm", "start_job", "read_feeds"] {
            XCTAssertFalse(LiveWorkClaim.onlyLooksUp(tool: tool), tool)
        }
        for tool in ["conduit_calendar", "conduit_phone", "conduit_health", "conduit_location"] {
            var claim = asked()
            claim.acted(tool: tool, at: 10.5)
            claim.said("I've created the note.", at: 11)
            XCTAssertTrue(claim.take(at: 11 + late), tool)
        }
    }

    func testAClaimStaysWhenALaterReplySaysSomethingElseIsNotDone() {
        var claim = asked()
        claim.said("I've created the note.", at: 11)
        claim.said("I haven't added the chart yet.", at: 12)
        XCTAssertTrue(claim.take(at: 12 + late))
    }

    func testAClaimWhoseRequestCameInAfterItCounts() {
        var claim = LiveWorkClaim()
        claim.said("I've created the note.", at: 10)
        claim.heard("Create a note", at: 11)
        XCTAssertTrue(claim.take(at: 11 + late))
        // Not one that said again what a call did.
        var backed = asked()
        backed.acted(tool: "start_job", at: 10.5)
        backed.said("I've created the note.", at: 11)
        backed.heard("Now add milk to the list", at: 12)
        XCTAssertFalse(backed.take(at: 12 + late))
    }

    func testWhatWasCalledOffOrTakenBackIsLetGo() {
        var off = asked()
        off.said("I'll create it.", at: 11)
        off.heard("Never mind", at: 12)
        XCTAssertFalse(off.take(at: 12 + late))
        off.said("Okay, I'll remove it.", at: 18)
        XCTAssertFalse(off.take(at: 18 + late))
        for text in ["Actually, I haven't created it yet.", "Shall I create it now?"] {
            var back = asked()
            back.said("I've created the note.", at: 11)
            back.said(text, at: 12)
            XCTAssertFalse(back.take(at: 12 + late), text)
        }
        var kept = asked()
        kept.said("I've created the note.", at: 11)
        kept.said("Anything else?", at: 12)
        XCTAssertTrue(kept.take(at: 12 + late))
    }

    func testANoteThatNeverArrivedIsDueAgainUnlessTheCallMovedOn() {
        var claim = asked()
        claim.said("I've created the note.", at: 11)
        XCTAssertTrue(claim.take(at: 20))
        claim.notSent(at: 20.1)
        XCTAssertTrue(claim.take(at: 20.1 + late))
        claim.acted(tool: "start_job", at: 25)
        claim.notSent(at: 25.1)
        XCTAssertFalse(claim.take(at: 40))
    }

    func testTheLastWordsOfAnUtteranceGoWithTheCallItsFirstWordsWentWith() {
        var claim = LiveWorkClaim()
        claim.acted(tool: "start_job", at: 10)
        claim.heard("Create a note", at: 12)
        claim.heard("Create a note with the dimensions", at: 14, more: true)
        claim.said("I've created the note.", at: 15)
        XCTAssertFalse(claim.take(at: 15 + late))
    }

    func testAClaimIsDroppedOnceTheWordsAfterItAskForNothingAndKeptThroughLatePieces() {
        var question = LiveWorkClaim()
        question.said("I've created the note.", at: 10)
        question.heard("I", at: 11)
        question.heard("Is it done?", at: 12, more: true)
        XCTAssertFalse(question.take(at: 12 + late))
        var claim = asked("Create a note")
        claim.said("I've created the note.", at: 11)
        claim.heard("Create a note with the dimensions", at: 11.5, more: true)
        claim.said("Anything else?", at: 12)
        XCTAssertTrue(claim.take(at: 12 + late))
    }

    func testAGrowingUtteranceIsJudgedWholeAndTheNoteWaitsWhileTheUserTalks() {
        var question = LiveWorkClaim()
        question.heard("I", at: 10)
        question.heard("Is it done?", at: 10.5, more: true)
        question.said("Yes, it's done.", at: 11)
        XCTAssertFalse(question.take(at: 11 + late))
        var claim = asked()
        claim.said("I've created the note.", at: 11)
        claim.heard("and make it blue", at: 14)
        XCTAssertFalse(claim.take(at: 11 + late))
        XCTAssertTrue(claim.take(at: 14 + late))
    }
}
