//
//  GuestWatch.swift
//  Conduit
//
//  The iPhone's half of guest access on Apple Watch: the switch, the
//  one-time invite the Watch joins with, and ending it. The Watch makes its
//  own keys (Shared/WatchVoice/WatchGuests.swift); this device's never go
//  to it. The owner's plugin decides everything else (`guest.watch`).
//

import Foundation
import UIKit

extension GuestAccess {
    /// The owner's plugin lets a guest's Watch in.
    var takesWatch: Bool { features.contains("watch") }

    /// What the Watch is told: nothing for an owner whose plugin has no Watch (or no longer).
    var watchOffer: WatchGuestOffer? {
        guard isJoined, takesWatch, let watchEpoch else { return nil }
        return WatchGuestOffer(owner: ownerInbox, name: ownerName, epoch: watchEpoch)
    }
}

extension GuestSession {
    /// On: nothing is asked of the owner until the Watch app opens and asks for its invite.
    @discardableResult
    func turnWatchOn() -> Bool {
        guard isLive, access.takesWatch else { return false }
        return update { $0.watchEpoch = GuestJoin.randomID(16) }
    }

    /// Off, once the owner's Hermes has ended it: a switch that reads Off is never a Watch that still works.
    func turnWatchOff() async throws {
        let epoch = access.watchEpoch
        _ = try await request("guest.watch", [.init("do", .string("remove"))])
        // Turned on again meanwhile, which that answer isn't about.
        guard access.watchEpoch == epoch else { return }
        guard update({ $0.watchEpoch = nil }) else { throw GuestRequestError(code: Self.watchUnsaved) }
    }

    /// The owner's Hermes ended the Watch, and only this device couldn't save it.
    nonisolated static let watchUnsaved = "unsaved"

    /// One Watch's way in: used once, for a few minutes, and good for this guest's own sharing only.
    func watchInvite(epoch: String) async throws -> String {
        guard isLive, access.takesWatch, access.watchEpoch == epoch else { throw GuestRequestError(code: "off") }
        let data = try await request("guest.watch", [.init("do", .string("invite")), .init("owner", .string(String(access.ownerName.prefix(64))))])
        guard isLive, access.watchEpoch == epoch else { throw GuestRequestError(code: "off") }
        guard let text = data["url"]?.string, let invite = GuestInvite.parse(text), invite.inbox == access.ownerInbox else {
            throw GuestRequestError(code: "unavailable")
        }
        return text
    }
}

extension GuestApp {
    /// Nil while the records can't be read: that's never "none".
    var watchOffers: [WatchGuestOffer]? {
        store.unreadable ? nil : store.joined.compactMap(\.watchOffer)
    }

    /// Answers a Watch asking for its invite.
    func answerWatch(owner: String, epoch: String) async -> WatchVoiceWire.Message {
        // The Watch can wake Conduit in the background, before anything on screen started its sessions.
        if store.unreadable { store.reload() }
        if session(ownerInbox: owner) == nil { refresh() }
        guard let session = session(ownerInbox: owner) else {
            return .guestInvited(owner: owner, invite: nil, code: store.unreadable ? "locked" : "off")
        }
        do {
            return .guestInvited(owner: owner, invite: try await session.watchInvite(epoch: epoch), code: nil)
        } catch let error as GuestRequestError {
            return .guestInvited(owner: owner, invite: nil, code: error.code)
        } catch {
            return .guestInvited(owner: owner, invite: nil, code: "unavailable")
        }
    }
}

/// The words of the Apple Watch switch in guest settings.
enum GuestWatchText {
    /// "Apple Watch, Eric": VoiceOver hears whose bots, where more than one owner has a switch.
    static func label(_ access: GuestAccess, of owners: Int) -> String {
        owners > 1 ? "Apple Watch, \(access.ownerName)" : "Apple Watch"
    }

    /// Turned on, it's true both before and after the Watch joined: nothing tells the iPhone which it is.
    static func caption(_ access: GuestAccess) -> String {
        access.watchEpoch == nil
            ? String(format: AppLocalization.string("Chat with %@'s bots on your Apple Watch, also away from your iPhone.", table: .rooms), access.ownerName)
            : AppLocalization.string("Works on your Apple Watch, also without your iPhone. If it isn't set up there yet, open Conduit on it once near your iPhone.", table: .rooms)
    }

    static func offFailed(_ access: GuestAccess, code: String?) -> String {
        if code == GuestSession.watchUnsaved { return AppLocalization.string("Couldn't save") }
        return String(format: AppLocalization.string(
            "%@'s Hermes hasn't confirmed it, so your Apple Watch may still have access. Try again.", table: .rooms), access.ownerName)
    }
}
