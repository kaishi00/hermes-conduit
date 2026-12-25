import XCTest
#if canImport(Conduit)
@testable import Conduit
#endif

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
            // As reported (issue 5324).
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
        ]
        for text in claims { XCTAssertTrue(LiveWorkClaim.claimsWork(text), text) }
        let notClaims = [
            "Shall I create the note?",
            "I've created a plan in my head. Want me to write it down?",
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

    func testARequestIsToldFromThanksAndQuestionsAboutHowThingsStand() {
        for text in ["Create a note with the dimensions", "Can you add the height?", "Forty centimetres high", "Yes, go ahead"] {
            XCTAssertTrue(LiveWorkClaim.asksForWork(text), text)
        }
        for text in ["Thanks!", "Okay, great.", "Did you create the note?", "So is it done?", "What's on it?", " "] {
            XCTAssertFalse(LiveWorkClaim.asksForWork(text), text)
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

    func testAResultMayBeSaidAgainAndACorrectionAfterItStillCounts() {
        var claim = asked()
        claim.acted(tool: "start_job", at: 10.5)
        claim.heard("Did you add the height?", at: 20)
        claim.said("Yes, I've added it.", at: 21)
        XCTAssertFalse(claim.take(at: 21 + late))
        claim.heard("Make it forty centimetres high", at: 30)
        claim.said("I've updated the note with the height.", at: 31)
        XCTAssertTrue(claim.take(at: 31 + late))
    }

    func testWordsTranscribedAfterTheCallTheyAskedForOweNothing() {
        var claim = LiveWorkClaim()
        claim.acted(tool: "start_job", at: 10)
        claim.heard("Create a note", at: 11)
        claim.said("I'll create it.", at: 12)
        XCTAssertFalse(claim.take(at: 12 + late))
    }

    func testAGrowingUtteranceIsJudgedWhole() {
        var claim = LiveWorkClaim()
        claim.heard("I", at: 10)
        claim.heard("Is it done?", at: 10.5, more: true)
        claim.said("Yes, it's done.", at: 11)
        XCTAssertFalse(claim.take(at: 11 + late))
    }

    func testItWaitsWhileTheUserTalksAndLetsGoOnceTheyMovedOn() {
        var claim = asked()
        claim.said("I've created the note.", at: 11)
        claim.heard("and make it blue", at: 14)
        XCTAssertFalse(claim.take(at: 11 + late))
        XCTAssertTrue(claim.take(at: 14 + late))
        var dropped = asked()
        dropped.said("I'll create it.", at: 11)
        dropped.heard("Never mind", at: 12)
        dropped.said("Sure, no problem.", at: 13)
        XCTAssertFalse(dropped.take(at: 20))
    }
}
