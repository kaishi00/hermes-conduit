import XCTest
@testable import Conduit

/// What a self-improvement review changed, as the plugin keeps it (desktop issue 1757).
final class ReviewChangesTests: XCTestCase {
    func testRouteAsksForEveryIdOnTheProfile() {
        XCTAssertEqual(ReviewChanges.route(sessionIDs: ["a", "b", "a"], profile: "work"),
                       "/api/plugins/conduit_push/review-changes?session_id=a&session_id=b&profile=work")
        XCTAssertEqual(ReviewChanges.route(sessionIDs: ["a"], profile: "default"),
                       "/api/plugins/conduit_push/review-changes?session_id=a")
    }

    /// A card's time: blank and newline-only read as none, a time that
    /// doesn't parse as unreadable, so that card doesn't open to nothing
    /// (issue 4536).
    func testCardTimeTellsNoTimeFromAnUnreadableOne() {
        XCTAssertEqual(ReviewChanges.cardTime(""), .none)
        XCTAssertEqual(ReviewChanges.cardTime("  "), .none)
        XCTAssertEqual(ReviewChanges.cardTime("\n\t"), .none)
        XCTAssertEqual(ReviewChanges.cardTime("yesterday-ish"), .unreadable)
        XCTAssertEqual(ReviewChanges.cardTime(" 1700000000\n"), .at(Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertEqual(ReviewChanges.cardTime("2026-12-14T10:00:00Z"),
                       .at(Date(timeIntervalSince1970: 1_797_242_400)))
    }

    /// Issue 4536: an open card reads its changes once, only while its host
    /// keeps them (so a capability that lands late reads then), never on a
    /// time that doesn't read.
    func testAnOpenCardReadsItsChangesOnceWhileItsHostKeepsThem() {
        XCTAssertNil(ReviewChanges.readsChanges(asked: false, hostKeeps: false, timestamp: ""), "no capability yet")
        XCTAssertEqual(ReviewChanges.readsChanges(asked: false, hostKeeps: true, timestamp: ""), ReviewChanges.CardTime.none,
                       "it landed: read now")
        XCTAssertNil(ReviewChanges.readsChanges(asked: true, hostKeeps: true, timestamp: ""), "already asked")
        XCTAssertNil(ReviewChanges.readsChanges(asked: false, hostKeeps: true, timestamp: "yesterday-ish"), "unreadable time")
        XCTAssertEqual(ReviewChanges.readsChanges(asked: false, hostKeeps: true, timestamp: "1700000000"),
                       .at(Date(timeIntervalSince1970: 1_700_000_000)))
    }

    func testParseKeepsOnlyChangesItKnows() {
        let reviews = ReviewChanges.parse(["reviews": [
            ["id": "r", "at": 5.0, "summary": "Memory updated", "changes": [
                ["area": "memory", "action": "added", "text": "x", "path": "/h/memories/MEMORY.md"],
                ["area": "odd", "action": "added"],
                ["area": "skill", "action": "changed"],
            ]],
            ["id": "empty", "at": 6.0, "changes": []],
        ]])
        XCTAssertEqual(reviews.count, 1)
        XCTAssertEqual(reviews[0].changes.map(\.area), [.memory])
        XCTAssertEqual(reviews[0].changes[0].openFolder, "/h/memories")
    }

    func testMatchFindsTheCardsReviewByItsWordsNearestItsTime() {
        func review(_ at: Double, _ summary: String) -> KeptReview {
            KeptReview(id: "\(Int(at))", at: Date(timeIntervalSince1970: at), summary: summary,
                       changes: [ReviewChange(id: 0, area: .memory, action: .added)])
        }
        let kept = [review(300, "Memory updated"), review(200, "Skill 'x' patched"), review(100, "Memory updated")]
        XCTAssertEqual(ReviewChanges.match(kept, summary: "Memory updated", at: Date(timeIntervalSince1970: 110))?.id, "100")
        XCTAssertEqual(ReviewChanges.match(kept, summary: "Memory updated", at: nil)?.id, "300")
        XCTAssertEqual(ReviewChanges.match(kept, summary: "Revisão: Skill 'x'  patched", at: nil)?.id, "200")
        XCTAssertEqual(ReviewChanges.match(kept, summary: "Memória atualizada", at: Date(timeIntervalSince1970: 290))?.id, "300")
        XCTAssertNil(ReviewChanges.match(kept, summary: "Memória atualizada", at: Date(timeIntervalSince1970: 900)))
        XCTAssertNil(ReviewChanges.match(kept, summary: "Memória atualizada", at: nil))
        // A card whose own review has gone takes no other with the same words.
        XCTAssertNil(ReviewChanges.match(kept, summary: "Memory updated", at: Date(timeIntervalSince1970: 300 + 86_400)))
    }

    func testASkillOpensInItsOwnFolder() {
        let change = ReviewChange(id: 0, area: .skill, action: .changed, name: "d", file: "references/ci.md",
                                  path: "/s/d/references/ci.md", folder: "/s/d")
        XCTAssertEqual(change.openFolder, "/s/d")
        XCTAssertNil(ReviewChange(id: 1, area: .skill, action: .removed, name: "gone").openFolder)
    }
}
