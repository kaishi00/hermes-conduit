import Foundation
import XCTest
@testable import Conduit

/// A manually advanced sleeper. Cancellation is deliberately uncooperative:
/// guards must also reject a task that returns after it was cancelled.
@MainActor
private final class MemoryTestClock {
    var time: TimeInterval = 0
    private var sleepers: [(TimeInterval, CheckedContinuation<Void, Error>)] = []
    private(set) var registrations = 0

    func sleep(_ seconds: TimeInterval) async throws {
        guard seconds > 0 else { await Task.yield(); return }
        try await withCheckedThrowingContinuation { continuation in
            sleepers.append((time + seconds, continuation))
            registrations += 1
        }
    }

    func advance(_ seconds: TimeInterval) {
        time += seconds
        let due = sleepers.filter { $0.0 <= time }
        sleepers.removeAll { $0.0 <= time }
        due.forEach { $0.1.resume() }
    }

    func finish() {
        let remaining = sleepers
        sleepers = []
        remaining.forEach { $0.1.resume(throwing: CancellationError()) }
    }
}

@MainActor
private final class MemoryLookupProbe {
    struct Request {
        let query: String
        let turn: GPTLiveMemoryTurn
        let byteLimit: Int
    }

    private(set) var requests: [Request] = []
    private var answers: [Int: CheckedContinuation<String, Error>] = [:]
    private(set) var active = 0
    private(set) var maximumActive = 0

    func lookup(_ query: String, _ byteLimit: Int, _ turn: GPTLiveMemoryTurn) async throws -> String {
        let number = requests.count
        requests.append(Request(query: query, turn: turn, byteLimit: byteLimit))
        active += 1
        maximumActive = max(maximumActive, active)
        defer { active -= 1 }
        return try await withCheckedThrowingContinuation { answers[number] = $0 }
    }

    func answer(_ number: Int, _ text: String) {
        answers.removeValue(forKey: number)?.resume(returning: text)
    }

    func fail(_ number: Int) {
        answers.removeValue(forKey: number)?.resume(throwing: URLError(.timedOut))
    }

    func cancel(_ number: Int) {
        answers.removeValue(forKey: number)?.resume(throwing: CancellationError())
    }

    func finish() {
        let remaining = Array(answers.values)
        answers = [:]
        remaining.forEach { $0.resume(throwing: CancellationError()) }
    }
}

@MainActor
private final class MemoryPermissionProbe {
    var allowed = true
    var transportAccepts = true
    var attempted: [String] = []
}

@MainActor
private final class MemoryCoordinatorHarness {
    let clock: MemoryTestClock
    let backend: MemoryLookupProbe
    let permission: MemoryPermissionProbe
    let coordinator: GPTLiveMemoryCoordinator

    init(minimumInterval: TimeInterval = 3, limit: Int = 20,
         timeoutSeconds: (@MainActor () -> TimeInterval)? = nil) {
        let clock = MemoryTestClock()
        let backend = MemoryLookupProbe()
        let permission = MemoryPermissionProbe()
        self.clock = clock
        self.backend = backend
        self.permission = permission
        coordinator = GPTLiveMemoryCoordinator(
            lookup: { query, bytes, turn, _ in try await backend.lookup(query, bytes, turn) },
            canUseMemory: { permission.allowed },
            deliver: { text in
                permission.attempted.append(text)
                return permission.transportAccepts
            },
            now: { clock.time },
            sleep: { try await clock.sleep($0) },
            minimumIntervalSeconds: minimumInterval,
            maximumRequestsPerMinute: limit,
            timeoutSecondsForLookup: timeoutSeconds
        )
    }

    func close() {
        coordinator.end()
        clock.finish()
        backend.finish()
    }

    func drain() async {
        for _ in 0..<20 { await Task.yield() }
    }

    func advance(_ seconds: TimeInterval) async {
        clock.advance(seconds)
        await drain()
    }

    func ask(_ text: String, utteranceID: UUID = UUID()) async {
        await stage(text, utteranceID: utteranceID)
        await advance(0.31)
    }

    func stage(_ text: String, utteranceID: UUID) async {
        let before = clock.registrations
        coordinator.updateTranscript(text, utteranceID: utteranceID)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while clock.registrations == before, coordinator.lastOutcome == nil, ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertTrue(clock.registrations > before || coordinator.lastOutcome != nil, "Wait for the debounce timer to register")
    }
}

@MainActor
final class GPTLiveMemoryCoordinatorTests: XCTestCase {
    func testStartingAndInactiveTranscriptsNeverPerformAGenericRecall() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        h.coordinator.updateTranscript("My email?", utteranceID: UUID())
        h.coordinator.begin()
        await h.advance(10)
        XCTAssertTrue(h.backend.requests.isEmpty)
        XCTAssertTrue(h.permission.attempted.isEmpty)
    }

    func testStableLatestTranscriptIsDebouncedAndConsecutiveDuplicatesAreOneRead() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        let turn = UUID()
        h.coordinator.begin()
        await h.stage("Am I allergic", utteranceID: turn)
        await h.advance(0.2)
        await h.stage("Am I allergic to peanuts?", utteranceID: turn)
        await h.advance(0.2)
        XCTAssertTrue(h.backend.requests.isEmpty)
        // An identical delta does not restart the stability timer.
        h.coordinator.updateTranscript("Am I allergic to peanuts?", utteranceID: turn)
        await h.advance(0.11)
        XCTAssertEqual(h.backend.requests.map(\.query), ["Am I allergic to peanuts?"])
        XCTAssertEqual(h.backend.requests.first?.byteLimit, GPTLiveMemoryCoordinator.payloadMaxUTF8Bytes)
        h.backend.answer(0, "I am allergic to peanuts, but peanut oil is unassessed.")
        await h.drain()
        h.coordinator.updateTranscript("Am I allergic to peanuts?", utteranceID: turn)
        await h.advance(5)
        XCTAssertEqual(h.backend.requests.count, 1)
        XCTAssertEqual(h.permission.attempted.count, 1)
    }

    func testCallScopeCarriesOnlyThePriorQueuedTurn() async throws {
        let h = MemoryCoordinatorHarness(minimumInterval: 0)
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("My keys?")
        guard let first = h.backend.requests.last?.turn else { return XCTFail("Missing lookup") }
        XCTAssertNil(first.requestBody["previous_revision"])
        h.backend.answer(0, "In the bowl")
        await h.drain()
        await h.ask("Where was it?")
        guard let second = h.backend.requests.last?.turn else { return XCTFail("Missing follow-up") }
        XCTAssertEqual(second.callID, first.callID)
        XCTAssertNotEqual(second.turnID, first.turnID)
        let bytes = try JSONSerialization.data(withJSONObject: second.requestBody)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(wire["call_id"] as? String, first.callID.uuidString.lowercased())
        XCTAssertEqual(wire["turn_id"] as? String, second.turnID.uuidString.lowercased())
        XCTAssertEqual(wire["revision"] as? UInt64, second.revision)
        XCTAssertEqual(wire["previous_revision"] as? UInt64, first.revision)
        h.permission.transportAccepts = false
        h.backend.answer(1, "In the bowl")
        await h.drain()
        await h.ask("Again?")
        XCTAssertNil(h.backend.requests.last?.turn.previousRevision)
        h.backend.answer(2, "")
        await h.drain()
        h.coordinator.end()
        h.coordinator.begin()
        await h.ask("Where was it?")
        XCTAssertNotEqual(h.backend.requests.last?.turn.callID, first.callID)
        XCTAssertNil(h.backend.requests.last?.turn.previousRevision)
    }

    func testRevisionsDropOldResultsAndCoalesceTheNewestWithoutOverlappingReads() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        let turn = UUID()
        h.coordinator.begin()
        await h.ask("My email?", utteranceID: turn)
        await h.ask("My daughter's email?", utteranceID: turn)
        await h.ask("My daughter's work email?", utteranceID: turn)
        XCTAssertEqual(h.backend.requests.count, 1)
        h.backend.answer(0, "owner@example.com")
        await h.drain()
        XCTAssertTrue(h.permission.attempted.isEmpty)
        await h.advance(2.5)
        XCTAssertEqual(h.backend.requests.map(\.query), ["My email?", "My daughter's work email?"])
        XCTAssertEqual(h.backend.maximumActive, 1)
        h.backend.answer(1, "family@example.net")
        await h.drain()
        XCTAssertEqual(h.permission.attempted, [GPTLiveMemoryCoordinator.referencePrefix + "family@example.net"])
    }

    func testRevisionAfterSchedulingSkipsTheOldDispatchAndItsQuotaCharge() async {
        let clock = MemoryTestClock()
        let utterance = UUID()
        var queries: [String] = []
        var readyToRevise: (() -> Void)?
        let coordinator = GPTLiveMemoryCoordinator(
            lookup: { query, _, _, _ in queries.append(query); return "" },
            canUseMemory: { true },
            deliver: { _ in false },
            now: {
                let revise = readyToRevise
                readyToRevise = nil
                revise?()
                return clock.time
            },
            sleep: { try await clock.sleep($0) },
            debounceSeconds: 0,
            maximumRequestsPerMinute: 1
        )
        defer { coordinator.end(); clock.finish() }
        coordinator.begin()
        // Change the revision as the first wake reserves its lookup task,
        // before that task can enter the provider.
        readyToRevise = { coordinator.updateTranscript("Am I allergic to peanuts?", utteranceID: utterance) }
        coordinator.updateTranscript("Am I allergic", utteranceID: utterance)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while coordinator.lastOutcome == nil, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(queries, ["Am I allergic to peanuts?"])
        XCTAssertEqual(coordinator.lastOutcome, .empty)
    }

    func testTheSameWordsInANewUserEntryAreANewLookupNotAContentCache() async {
        let h = MemoryCoordinatorHarness(minimumInterval: 0)
        defer { h.close() }
        let first = UUID()
        h.coordinator.begin()
        await h.ask("My email?", utteranceID: first)
        h.backend.answer(0, "first@example.com")
        await h.drain()
        await h.ask("My email?", utteranceID: first)
        XCTAssertEqual(h.backend.requests.count, 1)
        await h.ask("My email?", utteranceID: UUID())
        XCTAssertEqual(h.backend.requests.count, 2)
        h.backend.answer(1, "changed@example.com")
        await h.drain()
        XCTAssertEqual(h.permission.attempted.last, GPTLiveMemoryCoordinator.referencePrefix + "changed@example.com")
    }

    func testASRRevisionBackToEarlierTextStillGetsAFreshCurrentResult() async {
        let h = MemoryCoordinatorHarness(minimumInterval: 0)
        defer { h.close() }
        let turn = UUID()
        h.coordinator.begin()
        await h.ask("My email?", utteranceID: turn)
        await h.ask("My daughter's email?", utteranceID: turn)
        await h.ask("My email?", utteranceID: turn)
        h.backend.answer(0, "stale@example.com")
        await h.drain()
        XCTAssertTrue(h.permission.attempted.isEmpty)
        XCTAssertEqual(h.backend.requests.map(\.query), ["My email?", "My email?"])
        h.backend.answer(1, "current@example.com")
        await h.drain()
        XCTAssertEqual(h.permission.attempted.last, GPTLiveMemoryCoordinator.referencePrefix + "current@example.com")
    }

    func testEndingAndBeginningAnotherCallDiscardsAnUncooperativeOldReply() async {
        let h = MemoryCoordinatorHarness(minimumInterval: 0)
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("Old call allergy?")
        h.coordinator.end()
        h.coordinator.begin()
        await h.ask("New call email?")
        h.backend.answer(0, "The old call's fact")
        await h.drain()
        XCTAssertTrue(h.permission.attempted.isEmpty)
        // The retired read freed its slot without a backoff: the new call's
        // question goes at once, never alongside the old one.
        XCTAssertEqual(h.backend.requests.count, 2)
        XCTAssertEqual(h.backend.maximumActive, 1)
        h.backend.answer(1, "The new call's fact")
        await h.drain()
        XCTAssertEqual(h.permission.attempted, [GPTLiveMemoryCoordinator.referencePrefix + "The new call's fact"])
    }

    func testConsentIsCheckedAgainBeforeTheDebouncedLookup() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        h.coordinator.begin()
        await h.stage("My allergy?", utteranceID: UUID())
        h.permission.allowed = false
        await h.advance(0.31)
        XCTAssertTrue(h.backend.requests.isEmpty)
        XCTAssertEqual(h.coordinator.lastOutcome, .unavailable)
    }

    func testWaitingTransportRechecksConsentRevisionAndDeadline() async throws {
        let clock = MemoryTestClock()
        let permission = MemoryPermissionProbe()
        let started = expectation(description: "Transport saved its send check")
        var maySend: GPTLiveMemoryCoordinator.Permission?
        var reply: CheckedContinuation<String, Error>?
        let coordinator = GPTLiveMemoryCoordinator(
            lookup: { _, _, _, authorize in
                maySend = authorize
                return try await withCheckedThrowingContinuation {
                    reply = $0
                    started.fulfill()
                }
            },
            canUseMemory: { permission.allowed },
            deliver: { _ in XCTFail("A superseded lookup must never append evidence"); return false },
            now: { clock.time },
            sleep: { try await clock.sleep($0) },
            debounceSeconds: 0
        )
        defer {
            coordinator.end()
            clock.finish()
            reply?.resume(throwing: CancellationError())
        }
        coordinator.begin()
        let id = UUID()
        coordinator.updateTranscript("Private question", utteranceID: id)
        await fulfillment(of: [started], timeout: 2)
        let check = try XCTUnwrap(maySend)
        XCTAssertTrue(check())
        permission.allowed = false
        XCTAssertFalse(check())
        permission.allowed = true
        clock.time = 2
        XCTAssertFalse(check())
        clock.time = 0
        coordinator.updateTranscript("Corrected question", utteranceID: id)
        XCTAssertFalse(check())
    }

    func testConsentIsCheckedAgainBeforeDelivery() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("My allergy?")
        h.permission.allowed = false
        h.backend.answer(0, "A private source fact")
        await h.drain()
        XCTAssertTrue(h.permission.attempted.isEmpty)
        XCTAssertEqual(h.coordinator.lastOutcome, .unavailable)
    }

    func testScopeInvalidationDropsTheOldSourceAndDoesNotReuseItsResult() async {
        let h = MemoryCoordinatorHarness(minimumInterval: 0)
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("A source in the old profile")
        h.coordinator.invalidate()
        h.backend.answer(0, "PRIVATE_OTHER_PROFILE_CANARY")
        await h.drain()
        XCTAssertTrue(h.permission.attempted.isEmpty)
        await h.ask("A source in the new profile")
        XCTAssertEqual(h.backend.requests.count, 2)
        h.backend.answer(1, "The currently authorized source")
        await h.drain()
        XCTAssertEqual(h.permission.attempted, [GPTLiveMemoryCoordinator.referencePrefix + "The currently authorized source"])
    }

    func testARevokedLookupKeepsItsSlotButLeavesNoFailureCooldown() async {
        let h = MemoryCoordinatorHarness(minimumInterval: 0)
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("A source in the old profile")
        h.coordinator.invalidate()
        await h.ask("A source in the new profile")
        XCTAssertEqual(h.backend.requests.count, 1, "The retired read still holds its slot")
        h.backend.answer(0, "PRIVATE_OTHER_PROFILE_CANARY")
        await h.drain()
        XCTAssertEqual(h.backend.requests.count, 2, "Sharing turned off is not the provider failing")
        XCTAssertEqual(h.backend.maximumActive, 1)
    }

    func testAConfiguredLongerBudgetExtendsTheLookupCeiling() async {
        let h = MemoryCoordinatorHarness(minimumInterval: 0, timeoutSeconds: { 2.5 })
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("A question with a longer host budget")
        await h.advance(1.6)
        XCTAssertNil(h.coordinator.lastOutcome, "A 1.5 s ceiling must not cut off a configured 2 s budget")
        h.backend.answer(0, "Fact inside the configured budget")
        await h.drain()
        XCTAssertEqual(h.coordinator.lastOutcome, .queued)
        XCTAssertEqual(h.permission.attempted, [GPTLiveMemoryCoordinator.referencePrefix + "Fact inside the configured budget"])
    }

    func testTimeoutNeverFreesAnIgnoredCancellationSlotOrSendsItsLateResult() async {
        let h = MemoryCoordinatorHarness(minimumInterval: 0)
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("Old pending query")
        await h.advance(1.51)
        XCTAssertEqual(h.coordinator.lastOutcome, .timedOut)
        await h.ask("Newest pending query")
        await h.advance(11)
        XCTAssertEqual(h.backend.requests.count, 1)
        h.backend.answer(0, "Too late to send")
        await h.drain()
        XCTAssertTrue(h.permission.attempted.isEmpty)
        XCTAssertEqual(h.backend.requests.map(\.query), ["Old pending query", "Newest pending query"])
        XCTAssertEqual(h.backend.maximumActive, 1)
        h.backend.answer(1, "Current fact")
        await h.drain()
        XCTAssertEqual(h.coordinator.lastOutcome, .queued)
    }

    func testAbsoluteDeadlineWinsWhenTheTimeoutTaskHasNotRunYet() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("A time-sensitive fact?")
        // Simulate a busy MainActor: monotonic time passes, but the timer's
        // sleeping continuation has not been resumed/processed yet.
        h.clock.time += 2
        h.backend.answer(0, "A fact arriving after the allowed deadline")
        await h.drain()
        XCTAssertTrue(h.permission.attempted.isEmpty)
        XCTAssertEqual(h.coordinator.lastOutcome, .timedOut)
    }

    func testAProviderErrorHasCooldownAndDoesNotAutomaticallyLoopTheSameQuery() async {
        let h = MemoryCoordinatorHarness(minimumInterval: 0)
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("My email?")
        h.backend.fail(0)
        await h.drain()
        XCTAssertEqual(h.coordinator.lastOutcome, .failed)
        await h.advance(20)
        XCTAssertEqual(h.backend.requests.count, 1)
        await h.ask("My current email?")
        XCTAssertEqual(h.backend.requests.count, 2)
    }

    func testASendTheEligibilityGateStoppedLeavesNoFailureCooldown() async {
        let h = MemoryCoordinatorHarness(minimumInterval: 0)
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("My email?")
        // Consent turned off or the bridge replaced while the send waited: not the provider's failure.
        h.backend.cancel(0)
        await h.drain()
        await h.ask("My current email?", utteranceID: UUID())
        XCTAssertEqual(h.backend.requests.count, 2)
    }

    func testAChangedQueryStillWaitsForFailureCooldown() async {
        let h = MemoryCoordinatorHarness(minimumInterval: 0)
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("My email?")
        h.backend.fail(0)
        await h.drain()
        await h.stage("My current email?", utteranceID: UUID())
        await h.advance(9.9)
        XCTAssertEqual(h.backend.requests.count, 1)
        await h.advance(0.11)
        XCTAssertEqual(h.backend.requests.count, 2)
    }

    func testRequestsHaveMinimumSpacingEvenWhenResponsesAreFast() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("My email?")
        h.backend.answer(0, "owner@example.com")
        await h.drain()
        await h.ask("My allergy?")
        XCTAssertEqual(h.backend.requests.count, 1)
        await h.advance(2.7)
        XCTAssertEqual(h.backend.requests.count, 2)
    }

    func testRollingMinuteLimitKeepsTheNewestCandidateUntilQuotaReturns() async {
        let h = MemoryCoordinatorHarness(minimumInterval: 0, limit: 2)
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("First fact?")
        h.backend.answer(0, "First fact")
        await h.drain()
        await h.ask("Second fact?")
        h.backend.answer(1, "Second fact")
        await h.drain()
        await h.ask("Newest fact?")
        XCTAssertEqual(h.backend.requests.count, 2)
        await h.advance(59)
        XCTAssertEqual(h.backend.requests.count, 2)
        await h.advance(0.5)
        XCTAssertEqual(h.backend.requests.count, 3)
        XCTAssertEqual(h.backend.requests.last?.query, "Newest fact?")
    }

    func testReconnectDoesNotResetTheRollingRateLimit() async {
        let h = MemoryCoordinatorHarness(minimumInterval: 0, limit: 1)
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("The first call's question")
        h.backend.answer(0, "A fact")
        await h.drain()
        h.coordinator.end()
        h.coordinator.begin()
        await h.ask("The next call's question")
        XCTAssertEqual(h.backend.requests.count, 1)
        await h.advance(60)
        XCTAssertEqual(h.backend.requests.count, 2)
    }

    func testWholeChineseMultilineConditionsRemainUnmodifiedInOneAppend() async throws {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        let evidence = "我对花生过敏。\n但是花生油尚未确认。"
        h.coordinator.begin()
        await h.ask("我的过敏情况？")
        h.backend.answer(0, evidence)
        await h.drain()
        XCTAssertEqual(h.permission.attempted, [GPTLiveMemoryCoordinator.referencePrefix + evidence])
        let sent = try XCTUnwrap(h.permission.attempted.first)
        XCTAssertLessThanOrEqual(sent.utf8.count, GPTLiveProtocol.contextAppendMaxBytes)
        XCTAssertEqual(h.coordinator.lastOutcome, .queued)
    }

    func testExactlyOneFrameIncludingTheReferencePrefixIsAccepted() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("A bounded fact?")
        let payload = String(repeating: "a", count: GPTLiveMemoryCoordinator.payloadMaxUTF8Bytes)
        h.backend.answer(0, payload)
        await h.drain()
        XCTAssertEqual(h.permission.attempted.first?.utf8.count, GPTLiveProtocol.contextAppendMaxBytes)
        XCTAssertEqual(h.coordinator.lastOutcome, .queued)
    }

    func testOversizedResponseIsOmittedWholeNeverSplitBeforeItsCondition() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("My condition?")
        let payload = String(repeating: "我", count: GPTLiveMemoryCoordinator.payloadMaxUTF8Bytes / 3 + 1)
            + "\n但不要把它当作已确认。"
        h.backend.answer(0, payload)
        await h.drain()
        XCTAssertTrue(h.permission.attempted.isEmpty)
        XCTAssertEqual(h.coordinator.lastOutcome, .responseTooLarge)
    }

    func testEmptyProviderResultsNeverSendAReferencePrefixAlone() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("My condition?")
        h.backend.answer(0, " \n\t")
        await h.drain()
        XCTAssertTrue(h.permission.attempted.isEmpty)
        XCTAssertEqual(h.coordinator.lastOutcome, .empty)
    }

    func testTheServerCodePointQueryLimitRejectsComplexEmojiWithoutTruncation() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        h.coordinator.begin()
        let text = String(repeating: "👨‍👩‍👧‍👦", count: 72)
        XCTAssertLessThan(text.count, 500)
        XCTAssertGreaterThan(text.unicodeScalars.count, 500)
        await h.ask(text)
        XCTAssertTrue(h.backend.requests.isEmpty)
        XCTAssertEqual(h.coordinator.lastOutcome, .queryTooLong)
    }

    func testCanonicallyEquivalentRevisionStillHasToFitTheScalarLimit() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        let id = UUID()
        let composed = String(repeating: "\u{E9}", count: 500)
        let decomposed = String(repeating: "e\u{301}", count: 500)
        XCTAssertEqual(composed, decomposed)
        h.coordinator.begin()
        await h.ask(composed, utteranceID: id)
        XCTAssertEqual(h.backend.requests.count, 1)
        h.coordinator.updateTranscript(decomposed, utteranceID: id)
        h.backend.answer(0, "Obsolete memory")
        await h.drain()
        XCTAssertEqual(h.coordinator.lastOutcome, .queryTooLong)
        XCTAssertTrue(h.permission.attempted.isEmpty)
    }

    func testFiveHundredCodePointsAreQueriedWholeAndFiveHundredOneAreNot() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        h.coordinator.begin()
        let query = String(repeating: "x", count: 500)
        await h.ask(query)
        XCTAssertEqual(h.backend.requests.first?.query, query)
        h.backend.answer(0, "A bounded response")
        await h.drain()
        await h.ask(query + "x")
        XCTAssertEqual(h.backend.requests.count, 1)
        XCTAssertEqual(h.coordinator.lastOutcome, .queryTooLong)
    }

    func testAnEmptyNewUtteranceInvalidatesTheEarlierInFlightAnswer() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("My email?")
        h.coordinator.updateTranscript("", utteranceID: UUID())
        h.backend.answer(0, "owner@example.com")
        await h.drain()
        XCTAssertTrue(h.permission.attempted.isEmpty)
        XCTAssertEqual(h.backend.requests.count, 1)
    }

    func testARejectedTransportIsNotReportedAsQueued() async {
        let h = MemoryCoordinatorHarness()
        defer { h.close() }
        h.coordinator.begin()
        await h.ask("My email?")
        h.permission.transportAccepts = false
        h.backend.answer(0, "owner@example.com")
        await h.drain()
        XCTAssertEqual(h.coordinator.lastOutcome, .transportUnavailable)
    }
}
