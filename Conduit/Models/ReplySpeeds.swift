//
//  ReplySpeeds.swift
//  Conduit
//
//  How fast each reply of the open chat was written, in tokens per second,
//  for the reply row while Settings > Chat > Show reply speed is on. The
//  notifier plugin measures it from Hermes' model calls (the provider's own
//  output tokens over the time the model spent writing, each call timed from
//  its first streamed token) and ties each turn to the reply it ended on
//  (`GET /sessions/reply-speeds`, plugin 0.204.0+). Hermes' own figure, the
//  one its desktop status bar shows, averages the chat's last ten calls with
//  the wait for the first token in, so Conduit doesn't use it.
//
//  The same answer names who served each reply when an aggregator such as
//  OpenRouter picked a provider for it ("via DeepInfra"), for Settings >
//  Chat > Show provider: Hermes passes the response's serving provider to
//  the plugin's hook, which keeps it with the turn.
//

import Foundation

struct ReplySpeeds: Equatable {
    static let capability = "reply-speeds"
    static let path = "/api/plugins/conduit_push/sessions/reply-speeds"
    /// Settings > Chat > Show reply speed, kept on this device; off by default.
    static let preferenceKey = "conduit.chat.showReplySpeed"
    /// Settings > Chat > Show provider, kept on this device; off by default.
    static let providerPreferenceKey = "conduit.chat.showReplyProvider"

    /// The open chat it was read for (its id on screen).
    var chatID: String
    /// Each saved reply's speed, by Hermes' message id.
    var byRow: [Int: Double] = [:]
    /// The newest turn's speed while its reply isn't saved yet: the reply
    /// the chat still draws from the stream.
    var unsaved: Double?
    /// The newest turn's reply row, when the plugin found it saved.
    var newestRow: Int?
    /// Who served each saved reply, by Hermes' message id, when an
    /// aggregator said: in the order they first served its turn.
    var providersByRow: [Int: [String]] = [:]
    /// Who served the newest turn while its reply isn't saved yet.
    var unsavedProviders: [String]?

    /// The route for one chat, without its profile, which the request adds
    /// (`DashboardPath.withProfile`).
    static func route(sessionID: String) -> String? {
        guard let id = DashboardPath.encodedQueryComponent(sessionID) else { return nil }
        return "\(path)?session_id=\(id)"
    }

    init(chatID: String, byRow: [Int: Double] = [:], unsaved: Double? = nil) {
        self.chatID = chatID
        self.byRow = byRow
        self.unsaved = unsaved
    }

    init(chatID: String, response: [String: Any]) {
        self.chatID = chatID
        let replies = (response["replies"] as? [[String: Any]]) ?? []
        for (index, reply) in replies.enumerated() {
            let rate = Self.nonBool(reply["tokens_per_s"])?.doubleValue.nonZeroFinite
            let providers = Self.providers(reply["providers"])
            guard rate != nil || !providers.isEmpty else { continue }
            let newest = index == replies.count - 1
            if let row = Self.rowID(reply["row_id"]) {
                if let rate { byRow[row] = rate }
                if !providers.isEmpty { providersByRow[row] = providers }
                if newest { newestRow = row }
            } else if newest {
                unsaved = rate
                unsavedProviders = providers.isEmpty ? nil : providers
            }
        }
    }

    /// Nothing for the newest turn's reply apart from its row.
    var hasUnsaved: Bool { unsaved != nil || unsavedProviders != nil }

    /// Keeps what the switches that are on show: Show reply speed the
    /// speeds, Show provider the providers.
    mutating func keepOnly(speeds: Bool, providers: Bool) {
        if !speeds {
            byRow = [:]
            unsaved = nil
        }
        if !providers {
            providersByRow = [:]
            unsavedProviders = nil
        }
    }

    /// A new turn started or a read failed: nothing the last read said of
    /// its newest turn goes to the reply on screen, not even by lending its
    /// saved row's (a streamed reply of the next turn isn't that row).
    mutating func dropUnsaved() {
        unsaved = nil
        unsavedProviders = nil
        newestRow = nil
    }

    /// The newest turn's reply is saved, but the chat still draws it from
    /// the stream, under no row id until the chat reads its rows again: it
    /// shows the newest turn's speed, as an unsaved reply does (issue 4401).
    /// Not while a row on screen already has that id: it shows its own;
    /// nor when the newest reply on screen has a row id of its own (an older
    /// saved reply while the chat's rows are still coming in).
    mutating func lendNewestToStreamedReply(rowsOnScreen: [ChatMessage]) {
        guard !hasUnsaved, let row = newestRow, byRow[row] != nil || providersByRow[row] != nil,
              rowsOnScreen.last(where: { $0.role == .assistant })?.rowId == nil,
              !rowsOnScreen.contains(where: { $0.rowId == row }) else { return }
        unsaved = byRow[row]
        unsavedProviders = providersByRow[row]
    }

    /// The providers an aggregator named, as the plugin sent them: names
    /// only, never empty, at most four.
    private static func providers(_ value: Any?) -> [String] {
        guard let names = value as? [Any] else { return [] }
        var out: [String] = []
        for case let name as String in names {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed.count <= 64, !out.contains(trimmed) { out.append(trimmed) }
            if out.count == 4 { break }
        }
        return out
    }

    /// Hermes' message id: a whole positive number, never a Bool.
    private static func rowID(_ value: Any?) -> Int? {
        guard let number = nonBool(value), let row = Int(exactly: number.doubleValue), row > 0 else { return nil }
        return row
    }

    /// A JSON number, never a Bool (which NSNumber also carries).
    private static func nonBool(_ value: Any?) -> NSNumber? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number
    }

    /// "42 tok/s"; one decimal under 10 ("4.5 tok/s").
    static func label(_ rate: Double) -> String {
        AppLocalization.string("\(number(rate)) tok/s", table: .chat)
    }

    /// What VoiceOver says: "Written at 42 tokens per second".
    static func spokenLabel(_ rate: Double) -> String {
        AppLocalization.string("Written at \(number(rate)) tokens per second", table: .chat)
    }

    /// "via DeepInfra"; "via DeepInfra, Together" when the turn's calls
    /// went to more than one.
    static func providerLabel(_ providers: [String]) -> String {
        let names = providers.formatted(.list(type: .and, width: .narrow).locale(AppLocalization.formattingLocale))
        return AppLocalization.string("via \(names)", table: .chat)
    }

    /// What VoiceOver says: "Served by DeepInfra".
    static func spokenProviderLabel(_ providers: [String]) -> String {
        let names = providers.formatted(.list(type: .and).locale(AppLocalization.formattingLocale))
        return AppLocalization.string("Served by \(names)", table: .chat)
    }

    static func number(_ rate: Double) -> String {
        let locale = AppLocalization.formattingLocale
        return (rate * 10).rounded() < 100
            ? rate.formatted(.number.precision(.fractionLength(1)).locale(locale))
            : rate.formatted(.number.precision(.fractionLength(0)).locale(locale))
    }
}

private extension Double {
    /// A speed worth showing: finite and above zero.
    var nonZeroFinite: Double? { isFinite && self > 0 ? self : nil }
}
