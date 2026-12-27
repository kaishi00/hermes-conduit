import Foundation

/// The guest app's own words that the car's screen uses too (CarPlayGuestCoordinator).
enum GuestCarPlayWords {
    static var sharedWithYou: String { AppLocalization.string("Shared with you", table: .rooms) }
}
