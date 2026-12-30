import Foundation

enum GuestJoinError: Error, Equatable {
    case expired, used, unknown, alreadyJoined, staleBot, unavailable, unreachable, timedOut, storeUnreadable

    /// The owner's refusal code (guest_handlers.on_join / finish_join).
    init(code: String) {
        switch code {
        case "invite_expired": self = .expired
        case "invite_used": self = .used
        case "invite_unknown": self = .unknown
        case "already_joined": self = .alreadyJoined
        case "stale_bot": self = .staleBot
        default: self = .unavailable
        }
    }
}

extension GuestAccess {
    /// `body` sealed to this owner from this device, its link the device id.
    func sealed(kind: String, id: String, body: GuestJSON, at: Int64) throws -> Data {
        try RoomEnvelope.seal(body, kind: kind, id: id, link: deviceID, from: keys, toSign: ownerSign, toSeal: ownerSeal, at: at)
    }

    /// An envelope from this owner's lane, opened and checked, or nil (logged by kind only).
    func open(_ delivered: GuestDelivered, now: Int64) -> RoomEnvelope.Opened? {
        guard delivered.sender == GuestJoin.laneSender,
              let opened = try? RoomEnvelope.open(delivered.data, as: keys, senderSign: ownerSign, now: now),
              opened.from == ownerInbox else { return nil }
        return opened
    }
}

/// Join as guest (design: Invite and identity). The device makes a key
/// pair and an inbox for this owner, lets the owner's lane send into it,
/// and sends its join sealed to the owner with the invite's one-time
/// sender. The record is saved before the join goes, so a relaunch can
/// finish one that was cut off: the same keys and the same join again,
/// which the owner answers with the welcome it kept (finish_join).
@MainActor
enum GuestJoin {
    /// The sender the owner's lane sends into the guest's inbox as.
    nonisolated static let laneSender = "lane"
    nonisolated static let answerWait: TimeInterval = 20
    nonisolated static let totalWait: TimeInterval = 60
    nonisolated static let maxDeviceName = 80

    static func join(_ invite: GuestInvite, deviceName: String, store: GuestAccessStore, mailbox: GuestMailboxing,
                     now: @escaping () -> Date = Date.init) async throws -> GuestAccess {
        // Re-read first: a transient unreadable record (a locked Keychain) heals once it clears.
        store.reload()
        // The saved record exists but can't be read: joining would replace records this device can't see.
        guard !store.unreadable else { throw GuestJoinError.storeUnreadable }
        guard !invite.isExpired(now: now()) else { throw GuestJoinError.expired }
        if let existing = store.access(ownerInbox: invite.inbox) {
            if existing.isJoined { throw GuestJoinError.alreadyJoined }
            if existing.pendingJoin?.invite == invite.invite { return try await finish(existing, store: store, mailbox: mailbox, now: now) }
            store.remove(ownerInbox: invite.inbox)
        }
        let req = "j" + randomID(15)
        let name = String(deviceName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxDeviceName))
        let access = GuestAccess(
            ownerInbox: invite.inbox, ownerName: invite.owner, mailbox: invite.mailbox, ownerSign: invite.sign, ownerSeal: invite.seal,
            keys: .generate(), deviceID: "d" + randomID(21), laneToken: randomID(43),
            pendingJoin: .init(req: req, envelopeID: "j.\(req)", invite: invite.invite, secret: invite.secret,
                               inviteToken: invite.token, deviceName: name.isEmpty ? "Conduit" : name, exp: invite.exp),
            sendToken: nil, guestID: nil, guestName: nil, bots: invite.bots, cursor: 0, openTurns: [])
        guard store.save(access) else { throw GuestJoinError.unavailable }
        return try await finish(access, store: store, mailbox: mailbox, now: now)
    }

    /// Sends a saved join (again) and waits for its answer.
    static func finish(_ saved: GuestAccess, store: GuestAccessStore, mailbox: GuestMailboxing,
                       now: @escaping () -> Date = Date.init) async throws -> GuestAccess {
        guard let pending = saved.pendingJoin else { return saved }
        return try await store.finishOnce(owner: saved.ownerInbox, req: pending.req) {
            try await exchange(saved, pending: pending, store: store, mailbox: mailbox, now: now)
        }
    }

    private static func exchange(_ saved: GuestAccess, pending: GuestAccess.PendingJoin, store: GuestAccessStore,
                                 mailbox: GuestMailboxing, now: @escaping () -> Date) async throws -> GuestAccess {
        try Task.checkCancellation()
        guard store.access(ownerInbox: saved.ownerInbox)?.pendingJoin?.req == pending.req else { throw CancellationError() }
        var access = saved
        do {
            try await mailbox.register(keys: access.keys)
            try await mailbox.putSender(laneSender, token: access.laneToken, keys: access.keys)
        } catch let error as GuestMailboxError {
            throw error.isRetryable ? GuestJoinError.unreachable : GuestJoinError.unavailable
        }
        let body = GuestJSON.obj([
            "req": .string(pending.req), "invite": .string(pending.invite), "secret": .string(pending.secret),
            "inbox": .string(access.keys.inbox), "sign": .string(access.keys.signPublic.base64URLEncoded()),
            "seal": .string(access.keys.sealPublic.base64URLEncoded()), "token": .string(access.laneToken),
            "mailbox": .string(access.mailbox.absoluteString), "device": .obj(["name": .string(pending.deviceName)]),
        ])
        let envelope = try access.sealed(kind: "guest.join", id: pending.envelopeID, body: body, at: Int64(now().timeIntervalSince1970))
        let started = now()
        var sentAt: Date?
        var resent = false
        // Left (or replaced by another invite) while this waited: it's no longer the join to finish.
        func current() throws {
            guard store.access(ownerInbox: access.ownerInbox)?.pendingJoin?.req == pending.req else { throw CancellationError() }
        }
        while now().timeIntervalSince(started) < totalWait {
            try Task.checkCancellation()
            try current()
            if sentAt == nil || (!resent && now().timeIntervalSince(sentAt!) >= answerWait) {
                do {
                    try await mailbox.send(inbox: access.ownerInbox, token: pending.inviteToken, data: envelope,
                                           idempotencyKey: pending.envelopeID)
                } catch let error as GuestMailboxError where error.status == 401 || error.status == 404 {
                    // The invite's sender is gone: used, expired or cancelled.
                    try current()
                    store.remove(ownerInbox: access.ownerInbox)
                    throw TimeInterval(pending.exp) <= now().timeIntervalSince1970 ? GuestJoinError.expired : GuestJoinError.used
                } catch let error as GuestMailboxError where error.isRetryable {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }
                resent = sentAt != nil
                sentAt = now()
            }
            let wait = max(1, min(GuestMailbox.maxWait, Int(totalWait - now().timeIntervalSince(started))))
            let page: (envelopes: [GuestDelivered], next: Int64)
            do {
                page = try await mailbox.fetch(keys: access.keys, after: access.cursor, limit: 50, wait: wait)
            } catch let error as GuestMailboxError where error.isRetryable {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            // A fetch that started with a moment left can come back past the deadline: nothing is taken after it.
            try current()
            guard now().timeIntervalSince(started) < totalWait else { throw GuestJoinError.timedOut }
            for delivered in page.envelopes {
                guard let opened = access.open(delivered, now: Int64(now().timeIntervalSince1970)) else { continue }
                // A device-level revoke carries no req: it ends this join whatever it was for.
                if opened.kind == "guest.revoked" {
                    try current()
                    store.remove(ownerInbox: access.ownerInbox)
                    throw GuestJoinError.used
                }
                guard opened.body["req"]?.string == pending.req else { continue }
                if opened.kind == "guest.welcome", let guest = opened.body["guest"]?.string,
                   let token = opened.body["token"]?.string, GuestMailbox.isToken(token) {
                    access.guestID = guest
                    access.sendToken = token
                    if let owner = opened.body["owner"]?.string, !owner.isEmpty { access.ownerName = owner }
                    if let bots = opened.body["bots"]?.array {
                        access.bots = GuestBot.usable(bots)
                    }
                    // A new sign-in is new sharing: nothing an earlier one with this owner left behind is shown.
                    access.botShares = Dictionary(uniqueKeysWithValues: access.bots.map { ($0.id, randomID(12)) })
                    access.featureList = opened.body["features"]?.array?.compactMap(\.string)
                    access.pendingJoin = nil
                } else if opened.kind == "guest.reply", opened.body["ok"]?.bool == false {
                    let code = opened.body["code"]?.string ?? "unavailable"
                    try current()
                    if code != "unavailable" {
                        store.remove(ownerInbox: access.ownerInbox)
                    } else {
                        // Read past it, so a later try reaches the owner's next answer rather than this one again.
                        access.cursor = max(access.cursor, delivered.seq)
                        guard store.save(access) else { throw GuestJoinError.unavailable }
                        try? await mailbox.ack(keys: access.keys, through: delivered.seq)
                    }
                    throw GuestJoinError(code: code)
                }
            }
            // Rows that couldn't be read are read past, and acked, too.
            let hasRead = page.next > access.cursor
            access.cursor = max(access.cursor, page.next)
            if access.isJoined {
                // Saved before the welcome is acked: a save that fails leaves it in the inbox to be read again.
                try current()
                guard store.save(access) else { throw GuestJoinError.unavailable }
                if hasRead { try? await mailbox.ack(keys: access.keys, through: page.next) }
                return access
            }
            if hasRead { try? await mailbox.ack(keys: access.keys, through: page.next) }
        }
        throw GuestJoinError.timedOut
    }

    /// `count` random base64url characters.
    nonisolated static func randomID(_ count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = Data((0..<((count * 3 + 3) / 4)).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        return String(bytes.base64URLEncoded().prefix(count))
    }
}
