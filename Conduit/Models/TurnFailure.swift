//
//  TurnFailure.swift
//  Conduit
//
//  A turn that ended on an error, as `message.complete` reports it with
//  `status: "error"`: the error card a reply row draws in place of the
//  reply (Turn errors in docs/FEATURE_MAP.md).
//
//  Hermes' own contract, the one Hermes Desktop's error card reads
//  (agent/error_surface.py): `error_surface` names the layer that failed
//  (provider, auth, billing, endpoint, streaming, gateway, runtime, disk),
//  a code (a FailoverReason value such as rate_limit or format_error) and
//  whether a retry can help; `error` keeps the raw detail. A Hermes that
//  also sends `notice` (kind, ref, reset_at, actions) has already written
//  `text` for a person, with the reset time; without it, `text` may be the
//  raw provider error, so the card shows its own words and keeps the raw
//  text under Details.
//

import Foundation

struct TurnFailure: Equatable, Sendable {
    /// What went wrong, as the card names it.
    enum Kind: String, Equatable, Sendable {
        /// The account's or the gateway's usage limit (429 on the user's own key).
        case limit
        /// The provider is limiting everyone (an upstream 429).
        case busy
        /// The agent's spending budget is used up.
        case budget
        /// A 5xx, an overload or a timeout: worth trying again later.
        case outage
        /// The provider refused this request as sent (a 4xx).
        case rejected
        /// The conversation no longer fits the model.
        case tooLong = "too_long"
        /// The model isn't available.
        case noModel = "no_model"
        /// Sign-in to the provider was refused.
        case auth
        case generic
    }

    var kind: Kind
    /// error_surface.layer, when sent.
    var layer: String?
    /// error_surface.code, when sent.
    var code: String?
    /// Whether retrying unchanged can help (error_surface.retryable).
    var retryable: Bool
    var provider: String?
    var model: String?
    /// The raw error (`error`), for Details only.
    var detail: String
    /// The log reference Hermes wrote the raw detail under (`notice.ref`).
    var ref: String?
    /// When the limit lifts (`notice.reset_at`, Unix seconds).
    var resetAt: Date?
    /// Hermes wrote `text` for a person (it sent `notice`).
    var textIsForPeople: Bool

    /// The failure a `message.complete` payload reports, or nil for a
    /// completed turn.
    static func parse(_ payload: [String: AnyCodable]?) -> TurnFailure? {
        guard let payload, payload["status"]?.stringValue == "error" else { return nil }
        let surface = payload["error_surface"]?.objectValue
        let notice = payload["notice"]?.objectValue
        let layer = surface?["layer"]?.stringValue
        let code = surface?["code"]?.stringValue
        let kind = notice?["kind"]?.stringValue.flatMap(Kind.init(rawValue:))
            ?? kind(layer: layer, code: code)
        let reset = notice?["reset_at"]?.doubleValue.flatMap { seconds -> Date? in
            seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
        }
        let ref = notice?["ref"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        return TurnFailure(
            kind: kind,
            layer: layer,
            code: code,
            retryable: surface?["retryable"]?.boolValue ?? true,
            provider: surface?["provider"]?.stringValue,
            model: surface?["model"]?.stringValue,
            detail: payload["error"]?.descriptiveStringValue ?? "",
            ref: ref.flatMap { $0.isEmpty ? nil : $0 },
            resetAt: reset,
            textIsForPeople: notice != nil
        )
    }

    /// The card's kind from Hermes' error_surface alone (a Hermes that
    /// sends no notice).
    static func kind(layer: String?, code: String?) -> Kind {
        switch code {
        case "rate_limit": return .limit
        case "upstream_rate_limit": return .busy
        case "billing", "billing_unverified": return .budget
        case "overloaded", "server_error", "timeout", "stream_drop": return .outage
        case "context_overflow", "payload_too_large": return .tooLong
        case "model_not_found": return .noModel
        case "auth", "auth_permanent": return .auth
        case "format_error", "provider_policy_blocked", "content_policy_blocked",
             "invalid_encrypted_content", "multimodal_tool_content_unsupported",
             "image_too_large", "image_corrupt":
            return .rejected
        default: break
        }
        switch layer {
        case "auth": return .auth
        case "billing": return .budget
        case "streaming", "endpoint": return .outage
        default: return .generic
        }
    }

    /// Whether Retry can help: not for a budget, a refusal, a conversation
    /// too long or a sign-in failure, whatever the flag says.
    var offersRetry: Bool {
        switch kind {
        case .budget, .rejected, .tooLong, .auth: return false
        default: return retryable
        }
    }

    /// Whether another model is the way on.
    var offersSwitchModel: Bool {
        switch kind {
        case .limit, .busy, .outage, .rejected, .noModel, .generic: return true
        case .budget, .tooLong, .auth: return false
        }
    }

    /// The words the card shows under its title: Hermes' own when it wrote
    /// them for a person, its reference line taken off (Details has it);
    /// nil when the card's own words stand in for a raw error.
    func shownText(from content: String) -> String? {
        guard textIsForPeople else { return nil }
        let lines = content.components(separatedBy: "\n").filter { line in
            guard let ref else { return true }
            let bare = line.trimmingCharacters(in: CharacterSet(charactersIn: "_* \t"))
            return !(bare.hasSuffix(ref) && bare.count <= ref.count + 8)
        }
        let text = Self.droppingLeadingEmoji(
            lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        )
        return text.isEmpty ? nil : text
    }

    /// Hermes starts its notice with an emoji ("⏳ …", "⚠️ …"); the card
    /// draws its own symbol, so one leading emoji (a whole grapheme, its
    /// variation selector included) and the space after it go. A digit or
    /// a letter, which Unicode also counts as emoji-capable, stays.
    static func droppingLeadingEmoji(_ text: String) -> String {
        guard let first = text.first,
              let scalar = first.unicodeScalars.first,
              scalar.properties.isEmojiPresentation
                || (scalar.properties.isEmoji && first.unicodeScalars.contains("\u{FE0F}"))
        else { return text }
        return String(text.dropFirst().drop(while: \.isWhitespace))
    }

    /// Details' text, for Copy: technical English for bug reports (what
    /// failed, where, and the raw error).
    func diagnostics(shownText: String) -> String {
        let rawError = detail.isEmpty ? shownText : detail
        return [
            "── Hermes error details ──",
            layer.map { "layer: \($0)" },
            code.map { "code: \($0)" },
            "retryable: \(retryable)",
            provider.map { "provider: \($0)" },
            model.map { "model: \($0)" },
            ref.map { "ref: \($0)" },
            resetAt.map { "resets: \(ISO8601DateFormatter().string(from: $0))" },
            rawError.isEmpty ? nil : "error: \(rawError)",
        ].compactMap { $0 }.joined(separator: "\n")
    }
}
