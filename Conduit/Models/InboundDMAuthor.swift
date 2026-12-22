//
//  InboundDMAuthor.swift
//  Conduit
//
//  Who wrote a gateway direct message's inbound rows. Hermes keeps no
//  per-message author: a Mattermost (or Telegram, Slack, …) message to a
//  profile lands in that profile's session as a plain `user` row, so in a
//  multi-profile setup another agent's words read exactly like the
//  operator's own. What Hermes does keep is enough for a DM, and only a DM:
//
//  - The session row's `origin_json` names the platform, the `user_name`
//    the chat is with and its `chat_type` (the row also carries `chat_type`,
//    `user_id` and `source`). In a DM that one name is the only other
//    writer there is; in a group or channel it is at best whoever opened
//    the session, so those are never labelled.
//  - A row the operator submitted through a client carries a
//    `submission_id` in its `display_metadata`; a row the gateway brought
//    in does not.
//
//  Anything short of that evidence stays unlabelled rather than guessed:
//  no origin (a session from before Hermes kept one, or a listing that
//  doesn't carry it), a chat type that isn't plainly a DM, a row whose
//  payload carried no `display_metadata` at all to check, and the typed
//  rows a client writes itself (a steer, a refused turn, a queued prompt).
//  One gap is Hermes', not closable here: an operator row written before
//  `submission_id` existed, in a DM whose origin Hermes kept, has no mark
//  of its own and reads as inbound. A per-message author upstream would
//  retire this file.
//

import Foundation

enum InboundDMAuthor {
    /// The name a session row's inbound DM rows are labelled with, or nil
    /// when the row doesn't prove a one-to-one gateway chat. The name alone:
    /// the chat list already says which platform a chat came from, and a
    /// label repeating it on every row is noise.
    static func name(inSessionRow row: [String: AnyCodable]) -> String? {
        guard let origin = object(from: row["origin_json"]) else { return nil }
        // The origin and the row must not disagree about the chat's shape:
        // either could be the stale one, and a DM that became a group is
        // exactly the chat whose rows must not take one name.
        guard let originShape = text(origin["chat_type"])?.lowercased(),
              directChatTypes.contains(originShape) else { return nil }
        if let rowShape = text(row["chat_type"])?.lowercased(), rowShape != originShape { return nil }
        // A gateway platform, named: a local origin (the CLI, the dashboard,
        // an API run) is the operator, whoever its `user_name` says.
        guard let platform = text(origin["platform"])?.lowercased(),
              !localPlatforms.contains(platform) else { return nil }
        // The name Hermes kept, never the row's `display_name` (the chat's
        // own name on some platforms) and never a bare `user_id`.
        return text(origin["user_name"])
    }

    /// Chat types that are one other writer, as Hermes' adapters write them.
    /// "private" is left out on purpose: on some platforms it is a private
    /// channel, which has as many writers as a group.
    private static let directChatTypes: Set<String> = ["dm", "direct", "direct_message"]

    /// Origins that aren't a messaging platform bringing someone else in.
    private static let localPlatforms: Set<String> = [
        "cli", "local", "tui", "api", "dashboard", "web", "conduit", "cron", "webhook"
    ]

    /// Whether a persisted row's `display_metadata` marks it the operator's
    /// own submission. Nil when the payload says nothing either way — the
    /// field absent (a resume row, an older gateway) or unreadable — so the
    /// row is never labelled on missing evidence. A present null or object
    /// without a `submission_id` is Hermes saying no client submitted it.
    static func operatorSubmitted(metadata: AnyCodable?) -> Bool? {
        guard let metadata else { return nil }
        if metadata == .null { return false }
        guard let object = object(from: metadata) else { return nil }
        // A queued prompt was a client's, and a batched turn's row can carry
        // only its messages' ids together (gateway/session_display.py).
        if object["_queued_prompt"]?.boolValue == true { return true }
        if let batch = object["submission_ids"]?.arrayValue, !batch.isEmpty { return true }
        guard let submission = object["submission_id"], submission != .null else { return false }
        // An empty id marks nothing; any other value a client wrote is its own.
        return submission.stringValue.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? true
    }

    /// The label one transcript row shows in a chat whose inbound DM author
    /// is `dmAuthor`, or nil for the operator's rows and everything the
    /// evidence doesn't cover. Typed user rows are a client's own writing
    /// (a steer into a running turn, a refused turn's message), and a queued
    /// prompt was submitted by a client however it was kept, so neither
    /// takes the other writer's name.
    static func label(for message: ChatMessage, dmAuthor: String?) -> String? {
        guard let dmAuthor, message.role == .user,
              message.operatorSubmitted == false,
              message.displayKind == nil, !message.isQueuedPrompt else { return nil }
        return dmAuthor
    }

    /// A JSON object as Hermes may send one: parsed, or the unparsed text of
    /// the column it was kept in (`origin_json`, an older backend's
    /// `display_metadata`). Anything malformed reads as none.
    private static func object(from value: AnyCodable?) -> [String: AnyCodable]? {
        guard let value else { return nil }
        if let object = value.objectValue { return object }
        guard let text = value.stringValue,
              let data = text.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let object = parsed as? [String: Any] else { return nil }
        return object.mapValues { AnyCodable.from($0) }
    }

    private static func text(_ value: AnyCodable?) -> String? {
        let trimmed = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
