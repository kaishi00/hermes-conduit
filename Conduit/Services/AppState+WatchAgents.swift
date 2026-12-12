//
//  AppState+WatchAgents.swift
//  Conduit
//
//  The bots the Watch's Home offers to call (Eric picked "pick who to
//  call", 2026-11-29): the iPhone's dashboard's profiles, the one the
//  Watch's calls start on first, each with its name and a small picture,
//  then the other combined dashboards' bots it can call in place.
//

import Foundation
import ImageIO
import UIKit

extension AppState {
    /// The bots the Watch lists, nil with only one (Home keeps its one
    /// button then).
    /// In a combined group, the other dashboards' bots too, as Chats'
    /// profile strip orders them, while their dashboard is connected beside
    /// this one or can sign in quietly for the call (Conduit off screen let
    /// it go): the Watch calls them there with no switch (Eric picked
    /// "call in place, no switch", 2026-11-29). Each goes by
    /// "profile@<dashboard id>", as Siri's far profiles do.
    func watchAgents() -> [WatchPhoneContext.WatchAgent]? {
        // Asked once a dashboard: it may read the Keychain.
        var reach: [UUID: Bool] = [:]
        func reachable(_ id: UUID) -> Bool {
            if let known = reach[id] { return known }
            let can = watchCanReachFarDashboard(id)
            reach[id] = can
            return can
        }
        let choices: [WatchAgentChoice] = combinedProfileStrip(own: profiles).compactMap { chip in
            guard chip.isOther else { return WatchAgentChoice(profile: chip.profile, dashboardID: nil) }
            guard let id = chip.dashboardID, reachable(id) else { return nil }
            return WatchAgentChoice(profile: chip.profile, dashboardID: id)
        }
        let ordered = Self.watchAgentOrder(choices, first: handsFreeProfile)
        guard ordered.count > 1 else { return nil }
        let listed = Array(ordered.prefix(WatchPhoneContext.WatchAgent.limit))
        let urls = listed.map { choice in
            choice.dashboardID.map { farAvatarURL(for: choice.profile, on: $0) } ?? profileAvatarURL(for: choice.profile)
        }
        // Pictures no listed bot wears any more go.
        let paths = Set(urls.compactMap { $0?.path })
        Self.watchAgentPictures = Self.watchAgentPictures.filter { paths.contains($0.key) }
        Self.watchAgentPictureOrder.removeAll { !paths.contains($0) }
        let agents = zip(listed, urls).map { choice, url in
            guard let id = choice.dashboardID else {
                return WatchPhoneContext.WatchAgent(
                    profile: choice.profile,
                    name: profileDisplayName(choice.profile),
                    picture: url.flatMap(Self.keptWatchAgentPicture(at:))
                )
            }
            let place = combinedDashboardBadge(id)?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return WatchPhoneContext.WatchAgent(
                profile: ConduitProfileEntity.farID(profile: choice.profile, dashboardID: id),
                name: farBotName(choice.profile, on: id),
                picture: url.flatMap(Self.keptWatchAgentPicture(at:)),
                place: place.isEmpty ? nil : place
            )
        }
        return Self.watchAgentsWithinBudget(Array(agents))
    }

    /// A bot the Watch may list: a profile of the dashboard on screen
    /// (no dashboard), or of another combined dashboard.
    struct WatchAgentChoice: Equatable {
        let profile: String
        let dashboardID: UUID?
    }

    /// `choices` with the dashboard on screen's `first` (the hands-free
    /// profile) at the top, the rest in their order.
    nonisolated static func watchAgentOrder(_ choices: [WatchAgentChoice], first: String) -> [WatchAgentChoice] {
        guard let lead = choices.firstIndex(where: { $0.dashboardID == nil && profilesMatch($0.profile, first) }) else { return choices }
        var ordered = choices
        let head = ordered.remove(at: lead)
        return [head] + ordered
    }

    /// The pictures the application context has room for, in list order:
    /// each picture while it fits in what's left of `budget`; one that
    /// doesn't goes without (its initial shows).
    nonisolated static func watchAgentsWithinBudget(
        _ agents: [WatchPhoneContext.WatchAgent],
        budget: Int = WatchPhoneContext.WatchAgent.pictureBudget
    ) -> [WatchPhoneContext.WatchAgent] {
        var left = budget
        return agents.map { agent in
            var agent = agent
            if let size = agent.picture?.count {
                if size <= left { left -= size } else { agent.picture = nil }
            }
            return agent
        }
    }

    /// The dashboard's profiles with `first` (the hands-free profile, which
    /// a call from the Watch's button starts on) at the top, the rest in
    /// the dashboard's order.
    nonisolated static func watchAgentOrder(profiles: [String], first: String) -> [String] {
        guard let lead = profiles.first(where: { profilesMatch($0, first) }) else { return profiles }
        return [lead] + profiles.filter { !profilesMatch($0, first) }
    }

    /// Maximum number of cached Watch agent thumbnails kept in memory.
    static let watchAgentPicturesLimit = 64

    /// Each picture as last made for the Watch, by file and modification
    /// date: the context is built often, the pictures rarely change.
    private static var watchAgentPictures: [String: (modified: Date?, data: Data?)] = [:]
    private static var watchAgentPictureOrder: [String] = []

    static var cachedWatchAgentPictureCount: Int { watchAgentPictures.count }

    static func clearWatchAgentPictures() {
        watchAgentPictures.removeAll()
        watchAgentPictureOrder.removeAll()
    }

    static func keptWatchAgentPicture(at url: URL) -> Data? {
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if let kept = watchAgentPictures[url.path], kept.modified == modified {
            watchAgentPictureOrder.removeAll { $0 == url.path }
            watchAgentPictureOrder.append(url.path)
            return kept.data
        }
        let data = watchAgentPicture(at: url)
        watchAgentPictures[url.path] = (modified, data)
        watchAgentPictureOrder.removeAll { $0 == url.path }
        watchAgentPictureOrder.append(url.path)
        while watchAgentPictureOrder.count > watchAgentPicturesLimit {
            let evicted = watchAgentPictureOrder.removeFirst()
            watchAgentPictures.removeValue(forKey: evicted)
        }
        return data
    }

    /// The picture at `url` as a small square JPEG for the Watch: its
    /// middle square, WatchAgent.pictureSide px a side, read as a
    /// thumbnail. Nil when the file is gone or isn't an image.
    nonisolated static func watchAgentPicture(at url: URL) -> Data? {
        guard url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0 else { return nil }
        let side = Double(WatchPhoneContext.WatchAgent.pictureSide)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            // Big enough that its short side still covers the square.
            kCGImageSourceThumbnailMaxPixelSize: Int((side * max(width, height) / min(width, height)).rounded(.up)),
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = UIImage(cgImage: thumbnail)
        let edge = CGFloat(side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let square = UIGraphicsImageRenderer(size: CGSize(width: edge, height: edge), format: format).image { _ in
            let fill = edge / min(image.size.width, image.size.height)
            let drawn = CGSize(width: image.size.width * fill, height: image.size.height * fill)
            image.draw(in: CGRect(x: (edge - drawn.width) / 2, y: (edge - drawn.height) / 2,
                                  width: drawn.width, height: drawn.height))
        }
        return square.jpegData(compressionQuality: 0.7)
    }
}
