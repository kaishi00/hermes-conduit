import CryptoKit
import Foundation
import OSLog

/// One envelope read from the guest's inbox.
struct GuestDelivered: Equatable, Sendable {
    let seq: Int64
    let sender: String
    let data: Data
}

/// A rooms mailbox refusal, with the plugin's codes (room_mailbox.MailboxError).
struct GuestMailboxError: Error, Equatable {
    let code: String
    let status: Int?

    static let retryableStatuses: Set<Int> = [429, 502, 503, 504, 507]

    /// Worth waiting out and trying again: a busy or unreachable mailbox, never a refusal.
    var isRetryable: Bool {
        guard let status else { return code != "clock_off" }
        return Self.retryableStatuses.contains(status)
    }

    static let unreachable = GuestMailboxError(code: "unreachable", status: nil)
}

/// What the guest session and the join need from the mailbox, so tests can play the owner.
protocol GuestMailboxing: Sendable {
    func register(keys: GuestKeys) async throws
    func putSender(_ sender: String, token: String, keys: GuestKeys) async throws
    func fetch(keys: GuestKeys, after: Int64, limit: Int, wait: Int) async throws -> (envelopes: [GuestDelivered], next: Int64)
    func ack(keys: GuestKeys, through: Int64) async throws
    func send(inbox: String, token: String, data: Data, idempotencyKey: String) async throws
}

/// The rooms mailbox, as a guest device uses it (hermes-conduit-notifier
/// room_mailbox.py): its own inbox's owner calls, signed with the device's
/// key (`MailboxRequestSigner`), and sends into the owner's inbox with the
/// send token the owner gave it. Ids are checked before anything is sent.
struct GuestMailbox: GuestMailboxing {
    static let maxWait = 25
    // Match room_mailbox.py: pages stop at 1 MB of envelopes, before base64 and JSON.
    static let maxAnswerBytes = 4 * 1024 * 1024
    static let maxRefusalBytes = 4096
    /// A 401 whose Date is further off than this is the device's clock, not its key.
    static let clockSlack: TimeInterval = 300

    let url: URL
    var session: URLSession = .shared
    /// 64 bits, as a mailbox's places are: an older Apple Watch's `Int` ends in 2038.
    var clock: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }

    func register(keys: GuestKeys) async throws {
        let body = GuestJSON.obj(["key": .string(keys.signPublic.base64URLEncoded())]).encoded()
        _ = try await owner("POST", "/v1/inboxes", body: body, keys: keys)
    }

    func putSender(_ sender: String, token: String, keys: GuestKeys) async throws {
        guard RoomEnvelope.matches(sender, "^[A-Za-z0-9_-]{1,48}$"), Self.isToken(token) else {
            throw GuestMailboxError(code: "bad_request", status: nil)
        }
        let hash = Data(SHA256.hash(data: Data(token.utf8))).base64URLEncoded()
        let body = GuestJSON.obj(["token_sha256": .string(hash)]).encoded()
        _ = try await owner("PUT", "/v1/inboxes/\(keys.inbox)/senders/\(sender)", body: body, keys: keys)
    }

    func fetch(keys: GuestKeys, after: Int64, limit: Int = 50, wait: Int) async throws -> (envelopes: [GuestDelivered], next: Int64) {
        let wait = max(0, min(wait, Self.maxWait))
        var target = "/v1/inboxes/\(keys.inbox)/envelopes?after=\(max(0, after))&limit=\(limit)"
        if wait > 0 { target += "&wait=\(wait)" }
        let data = try await owner("GET", target, body: nil, keys: keys, timeout: TimeInterval(wait + 30))
        guard let page = try? GuestJSON.parse(data), let rows = page["envelopes"]?.array, let next = page["next"]?.int64 else {
            throw GuestMailboxError(code: "bad_answer", status: 200)
        }
        // One that can't be read is left out, and the rest and `next` still come: the same page asked for again
        // and again would hold up everything after it.
        let envelopes = rows.compactMap { row -> GuestDelivered? in
            guard let seq = row["seq"]?.int64, let sender = row["sender"]?.string, let text = row["body"]?.string,
                  let body = Data(base64Encoded: text) else { return nil }
            return GuestDelivered(seq: seq, sender: sender, data: body)
        }
        return (envelopes, next)
    }

    func ack(keys: GuestKeys, through: Int64) async throws {
        guard through > 0 else { return }
        _ = try await owner("POST", "/v1/inboxes/\(keys.inbox)/ack", body: GuestJSON.obj(["through": .integer(through)]).encoded(), keys: keys)
    }

    func send(inbox: String, token: String, data: Data, idempotencyKey: String) async throws {
        guard RoomEnvelope.matches(inbox, "^[A-Za-z0-9_-]{43}$"), Self.isToken(token),
              RoomEnvelope.matches(idempotencyKey, "^[A-Za-z0-9_.:-]{1,128}$") else {
            throw GuestMailboxError(code: "bad_request", status: nil)
        }
        var request = URLRequest(url: url.appendingPathComponent("v1/inboxes/\(inbox)/envelopes"))
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        request.httpBody = data
        _ = try await perform(request, signedAt: nil)
    }

    // MARK: - Helpers

    static func isToken(_ token: String) -> Bool {
        (1...512).contains(token.utf8.count) && token.utf8.allSatisfy { (0x21...0x7E).contains($0) }
    }

    private func owner(_ method: String, _ target: String, body: Data?, keys: GuestKeys,
                       timeout: TimeInterval = 30) async throws -> Data {
        guard let full = URL(string: target, relativeTo: url)?.absoluteURL,
              let components = URLComponents(url: full, resolvingAgainstBaseURL: false),
              let name = components.host?.lowercased() else { throw GuestMailboxError.unreachable }
        let host = components.port.map { "\(name):\($0)" } ?? name
        let bytes = body ?? Data()
        let ts = clock()
        var request = URLRequest(url: full)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue(try MailboxRequestSigner.authorization(keys.signingKey(), method: method, host: host, target: target,
                                                                body: bytes, ts: ts, nonce: MailboxRequestSigner.newNonce()),
                         forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return try await perform(request, signedAt: ts)
    }

    private func perform(_ request: URLRequest, signedAt: Int64?) async throws -> Data {
        let http: HTTPURLResponse
        var data = Data()
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let status = response as? HTTPURLResponse else { throw GuestMailboxError.unreachable }
            http = status
            if http.statusCode == 401, let signedAt, let date = http.value(forHTTPHeaderField: "Date").flatMap(Self.httpDate),
               abs(date.timeIntervalSince1970 - TimeInterval(signedAt)) > Self.clockSlack {
                throw GuestMailboxError(code: "clock_off", status: 401)
            }
            let success = (200..<300).contains(http.statusCode)
            let limit = success ? Self.maxAnswerBytes : Self.maxRefusalBytes
            func tooLarge() -> GuestMailboxError {
                Logger(subsystem: "com.milim.relay", category: "GuestMailbox").error("Mailbox response exceeded the byte limit")
                return GuestMailboxError(code: "bad_answer", status: http.statusCode)
            }
            guard http.expectedContentLength <= Int64(limit) else { throw tooLarge() }
            // Content-Length may be absent, wrong or the compressed length. Batch
            // Data appends without trusting a server-provided allocation size.
            var chunk = [UInt8]()
            chunk.reserveCapacity(16_384)
            for try await byte in bytes {
                guard data.count + chunk.count < limit else { throw tooLarge() }
                chunk.append(byte)
                if chunk.count == 16_384 {
                    data.append(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            data.append(contentsOf: chunk)
            if success { return data }
        } catch let error as GuestMailboxError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw GuestMailboxError.unreachable
        }
        let named = (try? GuestJSON.parse(data))?["error"]?.string
        let code = named ?? [401: "unauthorized", 404: "not_found", 429: "rate_limited"][http.statusCode] ?? "bad_answer"
        throw GuestMailboxError(code: code, status: http.statusCode)
    }

    private static func httpDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }
}
