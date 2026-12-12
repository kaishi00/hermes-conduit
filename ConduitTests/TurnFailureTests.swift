import Foundation
import XCTest
@testable import Conduit

/// A `message.complete` that ended its turn on an error: the error card's
/// facts (TurnFailure, Turn errors in docs/FEATURE_MAP.md).
final class TurnFailureTests: XCTestCase {

    private func params(_ json: String) -> AnyCodable {
        let data = Data(json.utf8)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return AnyCodable.from(obj)
    }

    func testACompletedTurnHasNoFailure() {
        let p = params(#"{"type":"message.complete","session_id":"s","payload":{"text":"Hi","status":"complete"}}"#)
        XCTAssertNil(StreamEventParser.turnFailure(params: p))
        XCTAssertNil(StreamEventParser.turnFailure(params: params(#"{"type":"message.delta","session_id":"s","payload":{"text":"x","status":"error"}}"#)))
    }

    /// A Hermes that sends only Hermes Desktop's error_surface: the card's
    /// kind comes from its code, and its own words stand in for the raw text.
    func testErrorSurfaceAloneGivesTheKindAndKeepsTheRawTextForDetails() throws {
        let p = params(#"""
        {"type":"message.complete","session_id":"s","payload":{
          "text":"API call failed after 3 retries: HTTP 429: Rate limit exceeded for api_key: abc",
          "status":"error","error":"HTTP 429: Rate limit exceeded for api_key: abc",
          "error_surface":{"layer":"provider","code":"rate_limit","retryable":true,"provider":"custom","model":"farm-primary"}}}
        """#)
        let failure = try XCTUnwrap(StreamEventParser.turnFailure(params: p))
        XCTAssertEqual(failure.kind, .limit)
        XCTAssertTrue(failure.offersRetry)
        XCTAssertTrue(failure.offersSwitchModel)
        XCTAssertFalse(failure.textIsForPeople)
        XCTAssertNil(failure.shownText(from: "API call failed after 3 retries: HTTP 429"))
        let details = failure.diagnostics(shownText: "")
        XCTAssertTrue(details.contains("code: rate_limit"))
        XCTAssertTrue(details.contains("model: farm-primary"))
        XCTAssertTrue(details.contains("api_key: abc"))
    }

    /// A Hermes that also sends `notice` wrote the text for a person: it is
    /// shown, its reference line left to Details, and the reset kept as a date.
    func testANoticeKeepsHermesWordsWithoutTheRefLineAndTheReset() throws {
        let p = params(#"""
        {"type":"message.complete","session_id":"s","payload":{
          "text":"⏳ J'ai atteint ma limite d'utilisation pour le moment.\n\n_Réf. a1b2c3d4_",
          "status":"error","error":"HTTP 429",
          "error_surface":{"layer":"provider","code":"rate_limit","retryable":true},
          "notice":{"kind":"limit","ref":"a1b2c3d4","lang":"fr","reset_at":1797000161,"actions":["retry","switch_model"]}}}
        """#)
        let failure = try XCTUnwrap(StreamEventParser.turnFailure(params: p))
        XCTAssertEqual(failure.kind, .limit)
        XCTAssertEqual(failure.ref, "a1b2c3d4")
        XCTAssertEqual(failure.resetAt, Date(timeIntervalSince1970: 1_797_000_161))
        XCTAssertEqual(
            failure.shownText(from: "⏳ J'ai atteint ma limite d'utilisation pour le moment.\n\n_Réf. a1b2c3d4_"),
            "J'ai atteint ma limite d'utilisation pour le moment."
        )
        // The card draws its own symbol: Hermes' leading emoji goes, its
        // variation selector included.
        XCTAssertEqual(
            failure.shownText(from: "⚠️ Le service du modèle a un problème.\n\n_Réf. a1b2c3d4_"),
            "Le service du modèle a un problème."
        )
        XCTAssertEqual(failure.shownText(from: "3 essais ont échoué."), "3 essais ont échoué.")
        XCTAssertTrue(failure.diagnostics(shownText: "").contains("ref: a1b2c3d4"))
    }

    func testKindsFromCodesAndLayers() {
        XCTAssertEqual(TurnFailure.kind(layer: "provider", code: "format_error"), .rejected)
        XCTAssertEqual(TurnFailure.kind(layer: "provider", code: "context_overflow"), .tooLong)
        XCTAssertEqual(TurnFailure.kind(layer: "provider", code: "server_error"), .outage)
        XCTAssertEqual(TurnFailure.kind(layer: "auth", code: "unknown"), .auth)
        XCTAssertEqual(TurnFailure.kind(layer: "billing", code: nil), .budget)
        XCTAssertEqual(TurnFailure.kind(layer: "gateway", code: "agent_init_failed"), .generic)
    }

    /// No Retry where retrying unchanged can't help, whatever the flag says.
    func testRetryIsOfferedOnlyWhereItCanHelp() {
        var failure = TurnFailure(kind: .rejected, retryable: true, detail: "", textIsForPeople: false)
        XCTAssertFalse(failure.offersRetry)
        XCTAssertTrue(failure.offersSwitchModel)
        failure.kind = .tooLong
        XCTAssertFalse(failure.offersRetry)
        XCTAssertFalse(failure.offersSwitchModel)
        failure.kind = .outage
        failure.retryable = false
        XCTAssertFalse(failure.offersRetry)
    }

    /// A structured JSON `error` payload still reaches Details and Copy.
    func testStructuredJSONErrorReachesDetails() throws {
        let p = params(#"""
        {"type":"message.complete","session_id":"s","payload":{
          "text":"Request failed",
          "status":"error",
          "error":{"status":400,"message":"bad tool schema"},
          "error_surface":{"layer":"provider","code":"format_error","retryable":false}}}
        """#)
        let failure = try XCTUnwrap(StreamEventParser.turnFailure(params: p))
        XCTAssertEqual(failure.kind, .rejected)
        XCTAssertTrue(failure.detail.contains("bad tool schema"))
        XCTAssertTrue(failure.diagnostics(shownText: "Request failed").contains("bad tool schema"))
    }

    @MainActor
    private func makeAppState() -> AppState {
        let suite = "TurnFailureTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let dashboard = SavedDashboard(id: UUID(), label: "Test", normalizedURL: "https://test.example")
        let registry = SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard])
        return AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
    }

    /// Completing a failed turn attaches `turnFailure` to the settled
    /// assistant reply row.
    @MainActor
    func testCompletedFailedTurnAttachesFailureToLastAssistantRow() {
        let state = makeAppState()
        state.setActiveSessionState(id: "s1")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        let failure = TurnFailure(
            kind: .limit,
            layer: "provider",
            code: "rate_limit",
            retryable: true,
            detail: "HTTP 429",
            textIsForPeople: false
        )

        state.handleStreamEvent(
            .messageComplete(
                sessionId: "s1",
                messageId: "r1",
                content: "API call failed: HTTP 429",
                reasoning: nil
            ),
            turnFailure: failure
        )
        state.finalizePendingStreamingCompletion()

        XCTAssertEqual(state.messages.last?.id, "r1")
        XCTAssertEqual(state.messages.last?.role, .assistant)
        XCTAssertEqual(state.messages.last?.turnFailure, failure)
    }

    /// A `.messageStart` arriving during a failed reply's drain window settles
    /// the pending completion with its card first, and a subsequent healthy
    /// completion never inherits the prior turn's failure.
    @MainActor
    func testMessageStartDuringDrainPreservesCardAndNextHealthyTurnStaysClean() {
        let state = makeAppState()
        state.setActiveSessionState(id: "s1")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "First", timestamp: "1")]
        let failure = TurnFailure(
            kind: .outage,
            layer: "provider",
            code: "server_error",
            retryable: true,
            detail: "HTTP 503",
            textIsForPeople: false
        )

        // Completion starts draining on screen; immediately followed by the next
        // turn's `.messageStart` before the 180-1200 ms drain timer fires.
        state.handleStreamEvent(
            .messageComplete(
                sessionId: "s1",
                messageId: "r1",
                content: "HTTP 503",
                reasoning: nil
            ),
            turnFailure: failure
        )
        state.handleStreamEvent(.messageStart(sessionId: "s1"))

        XCTAssertEqual(state.messages.last?.id, "r1")
        XCTAssertEqual(state.messages.last?.turnFailure, failure)

        // The subsequent healthy completion carries no failure.
        state.handleStreamEvent(.messageComplete(
            sessionId: "s1",
            messageId: "r2",
            content: "Healthy reply",
            reasoning: nil
        ))
        state.finalizePendingStreamingCompletion()

        XCTAssertEqual(state.messages.last?.id, "r2")
        XCTAssertNil(state.messages.last?.turnFailure)
    }

    /// A failed completion with empty reply text still appends an assistant
    /// row so the error card and Details render.
    @MainActor
    func testEmptyTextFailedCompletionCreatesAssistantFailureRow() {
        let state = makeAppState()
        state.setActiveSessionState(id: "s1")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        let failure = TurnFailure(
            kind: .outage,
            layer: "provider",
            code: "server_error",
            retryable: true,
            detail: "HTTP 503",
            textIsForPeople: false
        )

        state.handleStreamEvent(
            .messageComplete(
                sessionId: "s1",
                messageId: nil,
                content: "",
                reasoning: nil
            ),
            turnFailure: failure
        )
        state.finalizePendingStreamingCompletion()

        XCTAssertEqual(state.messages.count, 2)
        XCTAssertEqual(state.messages.last?.role, .assistant)
        XCTAssertEqual(state.messages.last?.content, "HTTP 503")
        XCTAssertEqual(state.messages.last?.turnFailure, failure)
    }

    /// A failed completion whose text is a system notice without a message ID
    /// must never attach its card to an earlier completed assistant reply.
    @MainActor
    func testSystemNoticeFailureDoesNotOverwriteEarlierAssistantReply() {
        let state = makeAppState()
        state.setActiveSessionState(id: "s1")
        state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1"),
            ChatMessage(id: "a1", role: .assistant, content: "Earlier good reply", timestamp: "2"),
        ]
        let failure = TurnFailure(
            kind: .generic,
            retryable: true,
            detail: "notice",
            textIsForPeople: false
        )

        state.handleStreamEvent(
            .messageComplete(
                sessionId: "s1",
                messageId: nil,
                content: "[System: session paused]",
                reasoning: nil
            ),
            turnFailure: failure
        )
        state.finalizePendingStreamingCompletion()

        let earlier = state.messages.first(where: { $0.id == "a1" })
        XCTAssertNil(earlier?.turnFailure)
        XCTAssertEqual(state.messages.last?.role, .system)
    }

    /// A distinct failed completion ID gets its own reply row even when its
    /// text repeats the previous failed assistant reply (e.g. a fast failure
    /// from another device before its user row is read in).
    @MainActor
    func testRepeatedFailedCompletionWithDistinctIDGetsItsOwnRow() {
        let state = makeAppState()
        state.setActiveSessionState(id: "s1")
        let fail1 = TurnFailure(
            kind: .limit,
            layer: "provider",
            code: "rate_limit",
            retryable: true,
            detail: "HTTP 429 first",
            textIsForPeople: false
        )
        let fail2 = TurnFailure(
            kind: .outage,
            layer: "provider",
            code: "server_error",
            retryable: true,
            detail: "HTTP 503 second",
            textIsForPeople: false
        )
        var firstReply = ChatMessage(id: "r1", role: .assistant, content: "Request failed", timestamp: "1")
        firstReply.turnFailure = fail1
        state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1"),
            firstReply,
        ]

        state.handleStreamEvent(
            .messageComplete(
                sessionId: "s1",
                messageId: "r2",
                content: "Request failed",
                reasoning: nil
            ),
            turnFailure: fail2
        )
        state.finalizePendingStreamingCompletion()

        XCTAssertEqual(state.messages.filter { $0.role == .assistant }.count, 2)
        XCTAssertEqual(state.messages.first(where: { $0.id == "r1" })?.turnFailure, fail1)
        XCTAssertEqual(state.messages.first(where: { $0.id == "r2" })?.turnFailure, fail2)
    }

    /// A chat left mid-turn attaches the failure to its live background row,
    /// and a subsequent healthy completion on that left chat stays clean.
    @MainActor
    func testLeftChatFailureAttachesToBackgroundRow() throws {
        let state = makeAppState()
        state.sessions = [
            SessionSummary(
                id: "a",
                alternateIds: [],
                title: "A",
                model: "Hermes",
                updatedLabel: "now",
                profile: "default",
                source: .chat,
                isActive: false,
                isArchived: false,
                lineageRootId: nil
            ),
            SessionSummary(
                id: "b",
                alternateIds: [],
                title: "B",
                model: "Hermes",
                updatedLabel: "now",
                profile: "default",
                source: .chat,
                isActive: false,
                isArchived: false,
                lineageRootId: nil
            ),
        ]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Run", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Working"))

        // Leave chat "a" mid-turn.
        state.setActiveSessionState(id: "b")
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle

        let failure = TurnFailure(
            kind: .busy,
            layer: "provider",
            code: "upstream_rate_limit",
            retryable: true,
            detail: "HTTP 429",
            textIsForPeople: false
        )
        state.handleStreamEvent(
            .messageComplete(
                sessionId: "a",
                messageId: "r-bg",
                content: "HTTP 429",
                reasoning: nil
            ),
            turnFailure: failure
        )

        let left = try XCTUnwrap(state.backgroundChats.first)
        XCTAssertEqual(left.rows.last?.id, "r-bg")
        XCTAssertEqual(left.rows.last?.turnFailure, failure)

        // A later healthy turn on that background chat does not inherit it.
        state.handleStreamEvent(.messageStart(sessionId: "a"))
        state.handleStreamEvent(.messageComplete(
            sessionId: "a",
            messageId: "r-bg-2",
            content: "Recovered",
            reasoning: nil
        ))
        XCTAssertEqual(left.rows.last?.id, "r-bg-2")
        XCTAssertNil(left.rows.last?.turnFailure)
    }

    /// A followed chat reopened on screen while finishing receives the same
    /// failure on both the followed copy and the screen's own row.
    @MainActor
    func testReopenedFollowedChatCompletionAppliesFailureToBothCopyAndScreen() throws {
        let state = makeAppState()
        state.sessions = [
            SessionSummary(
                id: "a",
                alternateIds: [],
                title: "A",
                model: "Hermes",
                updatedLabel: "now",
                profile: "default",
                source: .chat,
                isActive: false,
                isArchived: false,
                lineageRootId: nil
            ),
            SessionSummary(
                id: "b",
                alternateIds: [],
                title: "B",
                model: "Hermes",
                updatedLabel: "now",
                profile: "default",
                source: .chat,
                isActive: false,
                isArchived: false,
                lineageRootId: nil
            ),
        ]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Run", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Working"))

        // Leave chat "a" mid-turn, then reopen it while it is still followed.
        state.setActiveSessionState(id: "b")
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle
        XCTAssertEqual(state.backgroundChats.count, 1)

        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Run", timestamp: "1")]

        let failure = TurnFailure(
            kind: .limit,
            layer: "provider",
            code: "rate_limit",
            retryable: true,
            detail: "HTTP 429",
            textIsForPeople: false
        )
        state.handleStreamEvent(
            .messageComplete(sessionId: "a", messageId: "r-dual", content: "HTTP 429", reasoning: nil),
            turnFailure: failure
        )
        state.finalizePendingStreamingCompletion()

        let followed = try XCTUnwrap(state.backgroundChats.first)
        XCTAssertEqual(followed.rows.last?.id, "r-dual")
        XCTAssertEqual(followed.rows.last?.turnFailure, failure)
        XCTAssertEqual(state.messages.last?.id, "r-dual")
        XCTAssertEqual(state.messages.last?.turnFailure, failure)
    }

    /// Two failed completions buffered inside one reconciliation boundary
    /// replay with their own failures rather than overwriting each other.
    @MainActor
    func testReconciliationBufferedFailuresStayPairedWithTheirCompletions() {
        let state = makeAppState()
        state.setActiveSessionState(id: "s1")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.reconciliation = AppState.Reconciliation(
            token: UUID(),
            requestedSessionId: "s1",
            acceptedSessionIDs: ["s1"]
        )

        let failA = TurnFailure(
            kind: .limit,
            layer: "provider",
            code: "rate_limit",
            retryable: true,
            detail: "HTTP 429",
            textIsForPeople: false
        )
        let failB = TurnFailure(
            kind: .outage,
            layer: "provider",
            code: "server_error",
            retryable: true,
            detail: "HTTP 503",
            textIsForPeople: false
        )

        state.handleStreamEvent(
            .messageComplete(sessionId: "s1", messageId: "rA", content: "HTTP 429", reasoning: nil),
            turnFailure: failA
        )
        state.handleStreamEvent(.messageStart(sessionId: "s1"))
        state.handleStreamEvent(
            .messageComplete(sessionId: "s1", messageId: "rB", content: "HTTP 503", reasoning: nil),
            turnFailure: failB
        )

        state.replayForegroundBufferedEntries()
        state.finalizePendingStreamingCompletion()

        let rowA = state.messages.first(where: { $0.id == "rA" })
        let rowB = state.messages.first(where: { $0.id == "rB" })
        XCTAssertEqual(rowA?.turnFailure, failA)
        XCTAssertEqual(rowB?.turnFailure, failB)
    }

    func testFormattedResetTimeOmitsDateWhenToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let locale = Locale(identifier: "en_US_POSIX")
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 10, minute: 0)))
        let resetAt = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 15, minute: 30)))

        let formatted = TurnFailureCard.formattedResetTime(resetAt, now: now, calendar: calendar, locale: locale)
        let expected = resetAt.formatted(
            Date.FormatStyle(
                date: .omitted,
                time: .shortened,
                locale: locale,
                calendar: calendar,
                timeZone: calendar.timeZone
            )
        )
        XCTAssertEqual(formatted, expected)
        XCTAssertFalse(formatted.contains("Dec"))
        XCTAssertFalse(formatted.contains("Fri"))
    }

    func testFormattedResetTimeIncludesWeekdayAndDateWhenNotToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let locale = Locale(identifier: "en_US_POSIX")
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 10, minute: 0)))
        let resetAt = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 15, minute: 30)))

        let formatted = TurnFailureCard.formattedResetTime(resetAt, now: now, calendar: calendar, locale: locale)
        XCTAssertTrue(formatted.contains("Sat"), "Expected weekday in '\(formatted)'")
        XCTAssertTrue(formatted.contains("Dec"), "Expected month in '\(formatted)'")
        XCTAssertTrue(formatted.contains("12"), "Expected day in '\(formatted)'")
        XCTAssertFalse(formatted.contains(" at "), "Must not repeat 'at' inside 'Resets at %@': '\(formatted)'")
    }
}
