//
//  GuestShareTargets.swift
//  Conduit
//
//  The bots other people share with this device (guest access), as the
//  share sheet and Siri list them: names and ids only, in the App Group's
//  defaults. The app writes the list whenever it changes, so an owner who
//  stops sharing leaves it at once. No key, token or chat is ever in it.
//  Compiled into the app and the share extension.
//

import Foundation

/// One bot of one owner: the owner's guest inbox id, the bot's id there, and
/// which sharing of it (`GuestAccess.botShares`). A bot taken back and shared
/// again is another sharing, and gets nothing that was meant for the last.
struct ShareDraftGuest: Codable, Equatable, Hashable, Sendable {
    let owner: String
    let bot: String
    var share: String? = nil

    var isValid: Bool {
        [owner, bot, share ?? "-"].allSatisfy { !$0.isEmpty && $0.utf8.count <= 512 }
    }
}

struct SharedBotListing: Codable, Equatable, Identifiable, Sendable {
    let guest: ShareDraftGuest
    let ownerName: String
    let botName: String

    var id: ShareDraftGuest { guest }
}

/// The bots one owner shares, for a list with a heading per owner.
struct GuestShareOwner: Equatable, Identifiable {
    let id: String
    let name: String
    let bots: [SharedBotListing]

    static func groups(_ targets: [SharedBotListing]) -> [GuestShareOwner] {
        var order: [String] = []
        for target in targets where !order.contains(target.guest.owner) { order.append(target.guest.owner) }
        return order.map { owner in
            let bots = targets.filter { $0.guest.owner == owner }
            return GuestShareOwner(id: owner, name: bots.first?.ownerName ?? "", bots: bots)
        }
    }
}

enum GuestShareTargets {
    static let key = "share.guestBots"
    /// What a bot was called, by owner and bot (`nameKey`), for a saved
    /// shortcut whose bot was taken back. Kept only for `owners`, who still
    /// share something with this device: the rest goes on Leave or a revoke.
    static let namesKey = "share.guestBotNames"

    static func nameKey(_ guest: ShareDraftGuest) -> String { guest.owner + "|" + guest.bot }

    static func publish(_ targets: [SharedBotListing], owners: Set<String>, to defaults: UserDefaults) {
        var kept = names(from: defaults).filter { name in owners.contains { name.key.hasPrefix($0 + "|") } }
        for target in targets { kept[nameKey(target.guest)] = target.botName }
        if kept.isEmpty {
            defaults.removeObject(forKey: namesKey)
        } else {
            defaults.set(kept, forKey: namesKey)
        }
        guard !targets.isEmpty, let data = try? JSONEncoder().encode(targets) else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(data, forKey: key)
    }

    static func names(from defaults: UserDefaults? = ShareDraftSettings.groupDefaults) -> [String: String] {
        defaults?.dictionary(forKey: namesKey) as? [String: String] ?? [:]
    }

    static func read(from defaults: UserDefaults? = ShareDraftSettings.groupDefaults) -> [SharedBotListing] {
        guard let data = defaults?.data(forKey: key),
              let targets = try? JSONDecoder().decode([SharedBotListing].self, from: data) else { return [] }
        return targets.filter(\.guest.isValid)
    }
}
