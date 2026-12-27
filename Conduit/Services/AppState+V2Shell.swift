//
//  AppState+V2Shell.swift
//  Conduit
//
//  Read-only lookups the V2 navigation shell draws from (the classic
//  drawer's Projects list reads projectsWithUnread too). They add no state:
//  everything here derives from the catalog, read state and roster AppState
//  already owns.
//

import SwiftUI

extension AppState {
    /// A bot's own color, as its chat's glow shows it: the color picked
    /// for its profile or drawn from its photo, else its Hermes color, else
    /// its starter face's (StarterFaces). Bots Home's rings and the overview use it, so a
    /// ring matches the bot (build 248: the rings took the name's hue
    /// whenever Hermes kept no color).
    func botColor(_ bot: BotProfile) -> Color {
        if let carried = carriedCombinedGlow(bot.name) { return carried.color }
        return Self.botColor(bot, glow: profileGlowColors()[bot.name])
    }

    /// A combined dashboard just switched to: the color its bot wore on the
    /// grid as another dashboard's, until this one's profiles are in. Until
    /// then its colors are drawn from part of its profiles (the one in use
    /// alone), so a bot took another of its picture's colors, or the name's
    /// stand-in, for a moment: the same bot each switch (Eric, 2026-11-16:
    /// "green shouldn't even be raiden's color").
    private func carriedCombinedGlow(_ name: String) -> ProfileGlowRGB? {
        guard let id = activeDashboardID, let seen = combinedDashboardBots[id],
              let glow = seen.glows[name] else { return nil }
        // In once every bot is a listed profile and every picture it had
        // there is known here too (both load after the switch).
        let listed = Set(profiles.map { $0.lowercased() })
        let profilesIn = seen.bots.allSatisfy { listed.contains($0.name.lowercased()) }
        let picturesIn = seen.avatars.keys.allSatisfy { profileAvatarURLs[$0] != nil }
        return profilesIn && picturesIn ? nil : glow
    }

    static func botColor(_ bot: BotProfile, glow: ProfileGlowRGB?) -> Color {
        glow?.color ?? BotAvatarView.color(for: bot.shownColor, name: bot.name)
    }

    /// The color the backdrop's warm glow takes for a profile: the one
    /// picked for it or drawn from its photo (`profileGlowColors`), else the
    /// color its bot was given in Hermes, else its bot's starter face's,
    /// or nil (the gold accent) for a profile with no bot. The bot
    /// branch resolves the roster row like every other bot lookup
    /// (`linkedBot`), so it also answers a RENAME — an old name surviving
    /// only in previousNames — and it applies to any profile name that
    /// resolves to a roster bot, a workspace profile's name included.
    func profileGlowTint(_ profile: String) -> Color? {
        if let glow = profileGlowColors()[profile] { return glow.color }
        // The kept bots until Hermes answers (#1533). The common case has
        // no roster at all: one check, no passes.
        let roster = shownBotRoster
        guard !roster.isEmpty else { return nil }
        guard let bot = Self.linkedBot(named: profile, in: roster),
              let color = bot.shownColor else { return nil }
        return BotAvatarView.color(for: color, name: bot.name)
    }

    /// Which of `profiles` have a listed conversation with activity the
    /// user hasn't seen. Only rows this device has listed count, so a profile
    /// never opened here shows no dot rather than a guess (All lists the
    /// other profiles' rows). One walk of the
    /// catalog for the whole profile strip, which redraws with every top bar.
    func profilesWithUnread(among profiles: [String]) -> Set<String> {
        var unread = Set<String>()
        // Owners repeat across rows, so each distinct one is matched once.
        var profilesByOwner: [String: [String]] = [:]
        // All's combined read lists the other profiles' rows too.
        let others = isAllProfilesChatsOn && allProfilesCatalog.dashboardID == activeDashboardID
            ? allProfilesCatalog.sessions : []
        for session in sessions + others {
            guard unread.count < profiles.count else { break }
            // A Private guest's chat is theirs, not a profile's unread dot.
            guard !isGuestPrivateRow(session) else { continue }
            guard let owner = session.profile else { continue }
            let matched: [String]
            if let known = profilesByOwner[owner] {
                matched = known
            } else {
                matched = profiles.filter { profilesMatch(owner, $0) }
                profilesByOwner[owner] = matched
            }
            for profile in matched where !unread.contains(profile) {
                if chatReadState.isUnread(session, profile: profile, turnRunning: isTurnStillWriting(session)) {
                    unread.insert(profile)
                }
            }
        }
        return unread
    }

    /// Which projects hold a conversation with a reply the user hasn't
    /// seen (issue 1496): the chats the project tree lists, as its running
    /// count reads them, each from its catalog copy when the catalog has one.
    /// `list` is the projects shown: under All, every listed profile's,
    /// each row's previews from every profile that has it. Keyed by
    /// `listID`, since rows of different profiles can share an id.
    func projectsWithUnread(in list: [ProjectSummary]? = nil) -> Set<String> {
        var unread = Set<String>()
        // All's combined read holds the other profiles' chats, current
        // between loads of their trees, as the catalog is for the profile
        // in use's. Built only when a row lists another profile's chat.
        var othersByKey: [String: SessionSummary]?
        // Profiles match as profilesMatch reads them.
        func key(_ profile: String) -> String {
            profile.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() + "\u{1F}"
        }
        func otherCopy(of preview: SessionSummary, profile: String) -> SessionSummary? {
            if othersByKey == nil {
                var built: [String: SessionSummary] = [:]
                if isAllProfilesChatsOn && allProfilesCatalog.dashboardID == activeDashboardID {
                    let rows = allProfilesCatalog.sessions.filter { $0.combinedDashboardID == nil && $0.profile != nil }
                    // Own ids first, then shared ones (lineage root, alternate
                    // ids), as catalogRow reads them: a chat compacted after
                    // the tree read still finds its copy (issue 3894).
                    for ids in [Self.ownIDs, Self.sharedIDs] {
                        for row in rows {
                            let owner = row.profile ?? ""
                            for id in ids(row) where built[key(owner) + id] == nil {
                                built[key(owner) + id] = row
                            }
                        }
                    }
                }
                othersByKey = built
            }
            return (Self.ownIDs(preview) + Self.sharedIDs(preview)).lazy.compactMap { othersByKey?[key(profile) + $0] }.first
        }
        for project in list ?? projects {
            let hasUnread = shownPreviews(of: project).contains { preview in
                // The catalog holds the profile in use's chats only, so
                // another profile's preview reads All's copy, or its own.
                if let owner = preview.profile, !Self.profilesMatch(owner, activeProfile) {
                    return isSessionUnread(otherCopy(of: preview, profile: owner) ?? preview)
                }
                return isSessionUnread(catalogRow(answeringTo: preview) ?? preview)
            }
            if hasUnread { unread.insert(project.listID) }
        }
        return unread
    }

    /// Whether a voice call's screen is up or on its way up. Opening a call
    /// uncovers the chat the old drawer hid; the V2 shell keeps its list.
    var isVoiceCallScreenPresented: Bool {
        showVoiceSheet || showQwenLiveSheet || showGeminiLiveSheet || showGPTLiveSheet || showGrokLiveSheet || showLocalLiveSheet
    }

    /// The conversation a nested row (a call's job, a chat's call) sits
    /// under in the session list, for the gold "back to parent" link.
    func nestingParent(of session: SessionSummary) -> SessionSummary? {
        guard let key = sessionNestingParentKey(for: session), !key.isEmpty else { return nil }
        let candidates = activeProfileSessions + activeProfileCronSessions
        return candidates.first { candidate in
            candidate.id != session.id && (candidate.id == key || candidate.storedSessionId == key)
        }
    }
}
