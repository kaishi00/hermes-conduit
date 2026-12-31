//
//  RoomMutes.swift
//  Conduit
//
//  Muted group rooms: a room whose reply and failure pushes wait out the
//  mute (15 minutes, an hour, 3 hours, 8 hours, a day or until unmuted),
//  set from its Bots Home menu. The plugin keeps them per profile
//  (`/rooms/muted`, capability `room-mute`) and skips the pushes itself,
//  so the mute holds on every device paired with the profile. Approvals
//  and questions still notify. The durations are ChatMutes' own.
//
//  shortcut: the on-screen dashboard's profile only; a combined dashboard's
//  rooms mute on their own dashboard's read, as Done marks do for chats.
//

import Foundation

struct RoomMutes: Equatable {
    struct Mute: Equatable {
        let roomID: String
        /// When it ends; nil until the user unmutes it.
        let until: Date?

        func isActive(at now: Date) -> Bool {
            until.map { $0 > now } ?? true
        }
    }

    static let capability = "room-mute"
    static let path = "/api/plugins/conduit_push/rooms/muted"

    private(set) var mutes: [String: Mute] = [:]

    /// The room's mute while it lasts.
    func mute(for roomID: String, now: Date = Date()) -> Mute? {
        guard let mute = mutes[roomID], mute.isActive(at: now) else { return nil }
        return mute
    }

    /// When the next timed mute still lasting ends.
    func nextEnd(after now: Date) -> Date? {
        mutes.values.compactMap(\.until).filter { $0 > now }.min()
    }

    /// The room muted for `duration`, or unmuted (nil), before the plugin answers.
    func setting(_ roomID: String, duration: ChatMutes.Duration?, now: Date = Date()) -> RoomMutes {
        var next = self
        next.mutes.removeValue(forKey: roomID)
        if let duration {
            next.mutes[roomID] = Mute(roomID: roomID,
                                      until: duration.seconds.map { now.addingTimeInterval(TimeInterval($0)) })
        }
        return next
    }

    /// Without the mutes that ended by `now`.
    func droppingEnded(at now: Date) -> RoomMutes {
        var next = self
        next.mutes = next.mutes.filter { $0.value.isActive(at: now) }
        return next
    }

    static func path(profile: String) -> String {
        DashboardPath.withProfile(path, profile: profile)
    }

    /// The PUT's body: `mute_s` null mutes until unmuted, 0 unmutes.
    static func body(roomID: String, duration: ChatMutes.Duration?) -> [String: Any] {
        let seconds: Any = duration.map { $0.seconds.map { $0 as Any } ?? NSNull() } ?? 0
        return ["room_id": roomID, "mute_s": seconds]
    }

    /// The route's answer, read against this device's clock (`remaining_s`,
    /// so the host's clock doesn't matter); nil when it isn't one.
    static func mutes(from answer: [String: Any], now: Date = Date()) -> [Mute]? {
        guard let rows = answer["rooms"] as? [Any] else { return nil }
        return rows.compactMap { row -> Mute? in
            guard let row = row as? [String: Any], let roomID = row["room_id"] as? String, !roomID.isEmpty else { return nil }
            if row["remaining_s"] is NSNull || row["remaining_s"] == nil {
                return Mute(roomID: roomID, until: nil)
            }
            guard let remaining = (row["remaining_s"] as? NSNumber)?.doubleValue else { return nil }
            return Mute(roomID: roomID, until: now.addingTimeInterval(remaining))
        }
    }
}
