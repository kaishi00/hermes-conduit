import Foundation

/// The guest app's own words that the car's screen uses too (CarPlayGuestCoordinator).
@MainActor
enum GuestCarPlayWords {
    static var sharedWithYou: String { AppLocalization.string("Shared with you", table: .rooms) }

    /// Why a guest's call stopped, as the phone's call bars say it.
    static func stopped(_ call: GuestClassicCall) -> String {
        if call.failedInChat { return AppLocalization.string("Call stopped. The reason is in the chat.", table: .rooms) }
        return GuestLiveCall.overText(call.reason ?? "live_failed", sent: false)
    }
}
