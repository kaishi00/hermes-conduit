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
}
