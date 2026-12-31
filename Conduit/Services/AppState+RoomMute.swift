//
//  AppState+RoomMute.swift
//  Conduit
//
//  Muted group rooms (RoomMutes): read from the plugin and set from a
//  Bots Home room menu, kept on the host so its turn-end hooks skip the
//  room's pushes. On-screen dashboard only.
//

import Foundation

extension AppState {
    /// Mute is offered on a plugin that keeps muted rooms.
    var roomMuteAvailable: Bool {
        notifierPlugin.reports(RoomMutes.capability)
    }

    func canMuteRoom(_ room: GroupRoom) -> Bool {
        roomMuteAvailable && !room.isDisbanded
    }

    /// The room's mute while it lasts.
    func roomMute(_ roomID: String, now: Date = Date()) -> RoomMutes.Mute? {
        roomMutes.mute(for: roomID, now: now)
    }

    /// Mutes the room for `duration`, or unmutes it (nil): at once here,
    /// then on its host, whose answer replaces what this showed.
    func setRoomMute(_ roomID: String, duration: ChatMutes.Duration?) {
        guard roomMuteAvailable, let bridge = dashboardTicketBridge else { return }
        let profile = activeProfile
        roomMutes = roomMutes.setting(roomID, duration: duration)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let answer: [String: Any]?
            do {
                answer = try await bridge.requestJSON(
                    path: RoomMutes.path(profile: profile), method: "PUT",
                    body: RoomMutes.body(roomID: roomID, duration: duration))
            } catch {
                sessionCatalogLog.notice("Room mute not saved: \(LogRedaction.describing(error), privacy: .public)")
                if !(error is CancellationError), self.dashboardTicketBridge === bridge {
                    self.errorMessage = AppLocalization.string(
                        "Could not change this group chat's notifications: \(UserFacingError.message(for: error))",
                        table: .rooms)
                }
                return
            }
            guard self.dashboardTicketBridge === bridge,
                  let answer, let mutes = RoomMutes.mutes(from: answer) else {
                self.refreshRoomMutes()
                return
            }
            self.roomMutes = RoomMutes().replacing(mutes)
        }
    }

    /// Reads the rooms this profile muted. A read's answer replaces what
    /// this showed, so a mute set on another device shows here too.
    func refreshRoomMutes() {
        guard roomMuteAvailable, let bridge = dashboardTicketBridge else { return }
        let profile = activeProfile
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let answer = try? await bridge.requestJSON(path: RoomMutes.path(profile: profile)),
                  self.dashboardTicketBridge === bridge,
                  let mutes = RoomMutes.mutes(from: answer) else { return }
            self.roomMutes = RoomMutes().replacing(mutes)
        }
    }

    /// Drops the mutes that ended when the next one ends, so its menu's
    /// bell and "Unmute (Muted Until …)" go then, not at the next read.
    func scheduleRoomMuteEnd(now: Date = Date()) {
        let next = roomMutes.nextEnd(after: now)
        guard roomMutesEnd?.at != next else { return }
        roomMutesEnd?.task.cancel()
        guard let next else {
            roomMutesEnd = nil
            return
        }
        roomMutesEnd = (next, Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow) + 0.05))
            guard !Task.isCancelled, let self else { return }
            self.roomMutesEnd = nil
            let lasting = self.roomMutes.droppingEnded(at: Date())
            if lasting != self.roomMutes { self.roomMutes = lasting } else { self.scheduleRoomMuteEnd() }
        })
    }
}

private extension RoomMutes {
    /// A read's answer: every mute the host keeps now.
    func replacing(_ mutes: [Mute]) -> RoomMutes {
        var next = RoomMutes()
        for mute in mutes where mute.isActive(at: Date()) {
            next.mutes[mute.roomID] = mute
        }
        return next
    }
}
