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

import Foundation

struct ReplySpeeds: Equatable {
    static let capability = "reply-speeds"
    static let path = "/api/plugins/conduit_push/sessions/reply-speeds"
    /// Settings > Chat > Show reply speed, kept on this device; off by default.
    static let preferenceKey = "conduit.chat.showReplySpeed"

    /// The open chat it was read for (its id on screen).
    var chatID: String
    /// Each saved reply's speed, by Hermes' message id.
    var byRow: [Int: Double] = [:]
    /// The newest turn's speed while its reply isn't saved yet: the reply
    /// the chat still draws from the stream.
    var unsaved: Double?
    /// The newest turn's reply row, when the plugin found it saved.
    var newestRow: Int?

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
            guard let rate = Self.nonBool(reply["tokens_per_s"])?.doubleValue, rate.isFinite, rate > 0 else { continue }
            if let row = Self.rowID(reply["row_id"]) {
                byRow[row] = rate
                if index == replies.count - 1 { newestRow = row }
            } else if index == replies.count - 1 {
                unsaved = rate
            }
        }
    }

    /// The newest turn's reply is saved, but the chat still draws it from
    /// the stream, under no row id until the chat reads its rows again: it
    /// shows the newest turn's speed, as an unsaved reply does (issue 4401).
    /// Not while a row on screen already has that id: it shows its own;
    /// nor when the newest reply on screen has a row id of its own (an older
    /// saved reply while the chat's rows are still coming in).
    mutating func lendNewestToStreamedReply(rowsOnScreen: [ChatMessage]) {
        guard unsaved == nil, let row = newestRow, let rate = byRow[row],
              rowsOnScreen.last(where: { $0.role == .assistant })?.rowId == nil,
              !rowsOnScreen.contains(where: { $0.rowId == row }) else { return }
        unsaved = rate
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

    static func number(_ rate: Double) -> String {
        let locale = AppLocalization.formattingLocale
        return (rate * 10).rounded() < 100
            ? rate.formatted(.number.precision(.fractionLength(1)).locale(locale))
            : rate.formatted(.number.precision(.fractionLength(0)).locale(locale))
    }
}
