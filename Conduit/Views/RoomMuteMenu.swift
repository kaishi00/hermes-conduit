//
//  RoomMuteMenu.swift
//  Conduit
//
//  Mute Notifications for one group room (RoomMutes), from its Bots
//  Home room menu. A Rooms-feature file: its calls name only .rooms.
//

import SwiftUI

/// Mute Notifications (for 15 minutes, an hour, 3 hours, 8 hours, a day or
/// until unmuted) or Unmute Notifications for one group room (RoomMutes).
struct RoomMuteMenu: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let appState: AppState
    let room: GroupRoom

    var body: some View {
        if let mute = appState.roomMute(room.roomID) {
            Button {
                Haptics.light()
                appState.setRoomMute(room.roomID, duration: nil)
            } label: {
                Label(unmuteTitle(mute), systemImage: "bell")
            }
        } else {
            Menu {
                ForEach(ChatMutes.Duration.allCases) { duration in
                    Button(title(duration)) {
                        Haptics.light()
                        appState.setRoomMute(room.roomID, duration: duration)
                    }
                }
            } label: {
                Label(AppLocalization.string("Mute Notifications"), systemImage: "bell.slash")
            }
        }
        .task(id: room.roomID) { appState.refreshRoomMutes() }
    }

    /// Says until when, for a timed mute.
    private func unmuteTitle(_ mute: RoomMutes.Mute) -> String {
        guard let until = mute.until else { return AppLocalization.string("Unmute Notifications") }
        let time = until.formatted(date: Calendar.current.isDateInToday(until) ? .omitted : .abbreviated, time: .shortened)
        return AppLocalization.string("Unmute (Muted Until \(time))")
    }

    private func title(_ duration: ChatMutes.Duration) -> String {
        switch duration {
        case .fifteenMinutes: AppLocalization.string("For 15 Minutes")
        case .oneHour: AppLocalization.string("For 1 Hour")
        case .threeHours: AppLocalization.string("For 3 Hours")
        case .eightHours: AppLocalization.string("For 8 Hours")
        case .oneDay: AppLocalization.string("For 1 Day")
        case .untilUnmuted: AppLocalization.string("Until I Unmute")
        }
    }
}

