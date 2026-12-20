//
//  SharedChatSync.swift
//  Conduit
//
//  Composer drafts and starred chats shared between a profile's devices
//  through the notifier plugin's `/api/plugins/conduit_push/chats/sync`
//  route (capability `chat-sync`). Every record carries the epoch
//  milliseconds of its last change; the newest change per chat and kind
//  wins. A cleared draft or an unstarred chat is a timestamped tombstone,
//  so it is uploaded once and then settles the host's copy too.
//
//  The wire shape is shared with Hermes Desktop:
//
//      GET  -> {ok, revision, server_time, drafts: {chatId: {...}},
//               stars: {chatId: {starred, updated_at, by}}}
//      POST {installation_id, device, drafts?: {chatId: {...}}, stars?: {...}}
//
//  A draft record is {text, quotes?: [{author, text, comment?}], updated_at}
//  or {cleared: true, updated_at}; attachments stay on the device.
//

import Foundation

enum SharedChatSync {
    static let capability = "chat-sync"
    static let path = "/api/plugins/conduit_push/chats/sync"

    struct QuoteRecord: Codable, Equatable {
        var author: String
        var text: String
        var comment: String?

        init(author: String, text: String, comment: String? = nil) {
            self.author = author
            self.text = text
            self.comment = comment
        }

        init(quote: ComposerQuote) {
            self.init(author: quote.authorName, text: quote.text,
                      comment: quote.comment.isEmpty ? nil : quote.comment)
        }

        var composerQuote: ComposerQuote {
            ComposerQuote(authorName: author, text: text, comment: comment ?? "")
        }
    }

    struct DraftRecord: Codable, Equatable {
        var text: String?
        var quotes: [QuoteRecord]?
        var updatedAt: Double
        var cleared: Bool?
        /// Sent by the host on reads; a client upload lets the host name it.
        var by: String?

        init(text: String? = nil, quotes: [QuoteRecord]? = nil, updatedAt: Double,
             cleared: Bool? = nil, by: String? = nil) {
            self.text = text
            self.quotes = quotes
            self.updatedAt = updatedAt
            self.cleared = cleared
            self.by = by
        }

        enum CodingKeys: String, CodingKey {
            case text, quotes, cleared, by
            case updatedAt = "updated_at"
        }

        var isCleared: Bool { cleared == true }

        var hasSyncedContent: Bool {
            !isCleared && (!(text ?? "").isEmpty || !(quotes ?? []).isEmpty)
        }
    }

    struct StarRecord: Codable, Equatable {
        var starred: Bool
        var updatedAt: Double
        /// Sent by the host on reads; a client upload lets the host name it.
        var by: String?

        init(starred: Bool, updatedAt: Double, by: String? = nil) {
            self.starred = starred
            self.updatedAt = updatedAt
            self.by = by
        }

        enum CodingKeys: String, CodingKey {
            case starred, by
            case updatedAt = "updated_at"
        }
    }

    struct Snapshot: Equatable {
        var revision: Int
        var serverTime: Double?
        var drafts: [String: DraftRecord]
        var stars: [String: StarRecord]
    }

    struct Upload: Equatable {
        var drafts: [String: DraftRecord]
        var stars: [String: StarRecord]

        init(drafts: [String: DraftRecord] = [:], stars: [String: StarRecord] = [:]) {
            self.drafts = drafts
            self.stars = stars
        }

        var isEmpty: Bool { drafts.isEmpty && stars.isEmpty }
    }

    // MARK: - Draft conversion

    /// The quote records a draft would carry over the wire, in order.
    static func quoteRecords(from draft: ComposerDraft) -> [QuoteRecord] {
        (draft.replyReference?.quotes ?? []).map(QuoteRecord.init(quote:))
    }

    /// A draft's synced content, or nil when it has none (empty or
    /// attachment-only drafts are never uploaded).
    static func draftRecord(from draft: ComposerDraft, updatedAt: Double) -> DraftRecord? {
        let quotes = quoteRecords(from: draft)
        guard !draft.text.isEmpty || !quotes.isEmpty else { return nil }
        return DraftRecord(
            text: draft.text,
            quotes: quotes.isEmpty ? nil : quotes,
            updatedAt: updatedAt
        )
    }

    /// A remote draft as a local one. Attachments are the caller's own;
    /// quote message ids and passage markers are device-local, so they
    /// aren't carried across.
    static func composerDraft(from record: DraftRecord, attachments: [Attachment] = []) -> ComposerDraft {
        let quotes = (record.quotes ?? []).map(\.composerQuote)
        let reference = ComposerReplyReference(quotes: quotes, threadID: nil)
        return ComposerDraft(text: record.text ?? "", attachments: attachments, replyReference: reference)
    }

    // MARK: - Host answer / upload body

    /// The host's snapshot, or nil for an answer that isn't one (a failed
    /// request, another route's answer, or a body missing either map).
    static func snapshot(from response: [String: Any]) -> Snapshot? {
        guard bool(response["ok"]) == true,
              let rawDrafts = response["drafts"] as? [String: Any],
              let rawStars = response["stars"] as? [String: Any] else { return nil }
        var drafts: [String: DraftRecord] = [:]
        for (chatID, raw) in rawDrafts {
            guard let object = raw as? [String: Any],
                  let record = draftRecord(from: object) else { continue }
            drafts[chatID] = record
        }
        var stars: [String: StarRecord] = [:]
        for (chatID, raw) in rawStars {
            guard let object = raw as? [String: Any],
                  let record = starRecord(from: object) else { continue }
            stars[chatID] = record
        }
        let revision = (response["revision"] as? NSNumber)?.intValue ?? 0
        let serverTime = double(response["server_time"])
        return Snapshot(revision: revision, serverTime: serverTime, drafts: drafts, stars: stars)
    }

    static func snapshot(fromData data: Data) -> Snapshot? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return snapshot(from: object)
    }

    static func draftRecord(from object: [String: Any]) -> DraftRecord? {
        guard let updatedAt = double(object["updated_at"]) else { return nil }
        let cleared: Bool? = bool(object["cleared"]) == true ? true : nil
        let text: String?
        if let rawText = object["text"] {
            guard let value = rawText as? String else { return nil }
            text = value
        } else {
            text = nil
        }
        if cleared != true, text == nil { return nil }
        var quotes: [QuoteRecord]?
        if let rawQuotes = object["quotes"], !(rawQuotes is NSNull) {
            guard let items = rawQuotes as? [Any] else { return nil }
            var parsed: [QuoteRecord] = []
            for item in items {
                guard let item = item as? [String: Any],
                      let author = item["author"] as? String,
                      let quoteText = item["text"] as? String else { return nil }
                let rawComment = item["comment"] as? String
                parsed.append(QuoteRecord(
                    author: author,
                    text: quoteText,
                    comment: rawComment?.isEmpty == true ? nil : rawComment
                ))
            }
            quotes = parsed.isEmpty ? nil : parsed
        }
        return DraftRecord(
            text: text,
            quotes: quotes,
            updatedAt: updatedAt,
            cleared: cleared,
            by: object["by"] as? String
        )
    }

    static func starRecord(from object: [String: Any]) -> StarRecord? {
        guard let starred = bool(object["starred"]),
              let updatedAt = double(object["updated_at"]) else { return nil }
        return StarRecord(starred: starred, updatedAt: updatedAt, by: object["by"] as? String)
    }

    /// What this device uploads: every local record newer than the host's
    /// (or missing there), including tombstones.
    static func uploads(
        localDrafts: [String: DraftRecord],
        hostDrafts: [String: DraftRecord],
        localStars: [String: StarRecord],
        hostStars: [String: StarRecord]
    ) -> Upload {
        var upload = Upload()
        for (chatID, local) in localDrafts {
            // A record the host already holds at the same or a newer time
            // isn't uploaded: the host's copy stands on a tie, and the
            // server breaks simultaneous same-millisecond uploads by
            // installation id.
            if let host = hostDrafts[chatID], local.updatedAt <= host.updatedAt { continue }
            upload.drafts[chatID] = local
        }
        for (chatID, local) in localStars {
            if let host = hostStars[chatID], local.updatedAt <= host.updatedAt { continue }
            upload.stars[chatID] = local
        }
        return upload
    }

    static func requestBody(
        installationID: String,
        device: String,
        drafts: [String: DraftRecord],
        stars: [String: StarRecord]
    ) -> [String: Any] {
        var body: [String: Any] = [
            "installation_id": installationID,
            "device": device,
        ]
        if !drafts.isEmpty {
            body["drafts"] = drafts.mapValues { dictionary(for: $0) }
        }
        if !stars.isEmpty {
            body["stars"] = stars.mapValues { dictionary(for: $0) }
        }
        return body
    }

    static func dictionary(for record: DraftRecord) -> [String: Any] {
        var object: [String: Any] = ["updated_at": record.updatedAt]
        if record.isCleared {
            object["cleared"] = true
            return object
        }
        object["text"] = record.text ?? ""
        if let quotes = record.quotes, !quotes.isEmpty {
            object["quotes"] = quotes.map { quote -> [String: Any] in
                var item: [String: Any] = ["author": quote.author, "text": quote.text]
                if let comment = quote.comment, !comment.isEmpty { item["comment"] = comment }
                return item
            }
        }
        return object
    }

    static func dictionary(for record: StarRecord) -> [String: Any] {
        [
            "starred": record.starred,
            "updated_at": record.updatedAt,
        ]
    }

    private static func bool(_ value: Any?) -> Bool? {
        if let value = value as? Bool { return value }
        if let value = value as? NSNumber { return value.boolValue }
        return nil
    }

    private static func double(_ value: Any?) -> Double? {
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        return nil
    }
}
