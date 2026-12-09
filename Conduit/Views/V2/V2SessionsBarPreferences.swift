import Foundation

/// Opt-in ways to shorten the shared bar. Defaults keep every chip and
/// control: switching profiles still takes one tap until the user opts out.
enum V2SessionsBarPreferences {
    /// Every profile's chip, or just the active one opening the profiles list.
    enum Profiles: String, CaseIterable, Identifiable {
        case all
        case currentOnly = "current"

        var id: String { rawValue }
        static let key = "conduit.v2.sessionsBar.profiles"
        static let defaultValue = Profiles.all
    }

    static let showsProjectsKey = "conduit.v2.sessionsBar.projects"
    static let showsPulseKey = "conduit.v2.sessionsBar.pulse"
    static let showsArtifactsKey = "conduit.v2.sessionsBar.artifacts"
    static let showsInboxKey = "conduit.v2.sessionsBar.inbox"
    static let showsPagesKey = "conduit.v2.sessionsBar.pages"
    static let showsProjectsDefault = true
    static let showsPulseDefault = true
    static let showsArtifactsDefault = true
    static let showsInboxDefault = true
    static let showsPagesDefault = true
}

/// One read-only resolution for the bar and its list, so a hidden control
/// cannot leave the list on a page the user can no longer switch away from.
struct V2SessionsBarControls: Equatable {
    enum Presentation: String { case sessions, projects }

    let profiles: V2SessionsBarPreferences.Profiles
    let showsProjects: Bool
    let showsPulse: Bool
    let showsArtifacts: Bool
    let showsInbox: Bool
    /// Live Pages' way in, while a store that keeps pages is in reach.
    var showsPages = false
    let presentation: Presentation

    /// Current only leaves the bar one chip, so the way between All and a
    /// single profile has to live in the two sheets: the profiles sheet a
    /// single profile's chip opens carries the way into All while All chats
    /// is off, and the All-profiles sheet carries the way back out while it's
    /// on. Both read here, so the pair can be tested without a device: the
    /// first going missing is what made All unreachable under Current only
    /// (Greptile, #2020).
    static func showsAllChatsRow(profiles: V2SessionsBarPreferences.Profiles,
                                 allProfilesChatsOn: Bool,
                                 allProfilesAvailable: Bool) -> Bool {
        profiles == .currentOnly && !allProfilesChatsOn && allProfilesAvailable
    }

    static func showsShowOnlyRow(profiles: V2SessionsBarPreferences.Profiles,
                                 allProfilesChatsOn: Bool) -> Bool {
        profiles == .currentOnly && allProfilesChatsOn
    }

    /// What the strip draws: every profile's chip, the All chip on its own,
    /// or the active profile's chip on its own. Current only is what takes
    /// the row away; the All chip is drawn only while All chats is on with
    /// two profiles to list (issue 2012).
    enum StripStyle: Equatable { case strip, allChip, singleChip }

    static func stripStyle(profiles: V2SessionsBarPreferences.Profiles,
                           allChipDrawn: Bool) -> StripStyle {
        guard profiles == .currentOnly else { return .strip }
        return allChipDrawn ? .allChip : .singleChip
    }

    /// The list's write-back, not the resolve step: once it sees Projects
    /// hidden, a stored Projects page becomes Sessions, so showing Projects
    /// again starts there. Only the list writes, so another window's render
    /// never does.
    static func hidesStoredProjectsPage(_ storedPage: String?, showsProjects: Bool) -> Bool {
        !showsProjects && storedPage == Presentation.projects.rawValue
    }

    /// The Projects switch going off takes a stored Projects page with it,
    /// wherever the write came from: the Settings tap, another device's sync,
    /// or an old value. The list clears one it sees too, but it can't see a
    /// switch turned off and on again while it isn't drawing.
    static func clearStoredProjectsPage(defaults: UserDefaults = .standard) {
        guard defaults.string(forKey: V2ChatsView.presentationKey) == Presentation.projects.rawValue else { return }
        defaults.set(Presentation.sessions.rawValue, forKey: V2ChatsView.presentationKey)
    }

    /// A synced "off" clears this device's stored page only when this device
    /// has the Sessions bar at all: the drawer shell shares the page key and
    /// has no Projects switch, so another device's choice mustn't move it.
    static func clearStoredProjectsPageForSyncedOff(usesV2: Bool, defaults: UserDefaults = .standard) {
        guard usesV2 else { return }
        clearStoredProjectsPage(defaults: defaults)
    }

    /// Pulse remains inside the profile's own capability gate. Hidden
    /// Projects resolves even an old value or another window's write to
    /// Sessions without writing during a render. All lists every profile's
    /// projects there (desktop issue 1165), so it no longer does.
    static func resolve(defaults: UserDefaults = .standard,
                        pulseAvailable: Bool,
                        inboxAvailable: Bool = false,
                        pagesAvailable: Bool = false) -> V2SessionsBarControls {
        let profiles = defaults.string(forKey: V2SessionsBarPreferences.Profiles.key)
            .flatMap(V2SessionsBarPreferences.Profiles.init(rawValue:))
            ?? V2SessionsBarPreferences.Profiles.defaultValue
        let projects = defaults.object(forKey: V2SessionsBarPreferences.showsProjectsKey) as? Bool
            ?? V2SessionsBarPreferences.showsProjectsDefault
        let pulse = defaults.object(forKey: V2SessionsBarPreferences.showsPulseKey) as? Bool
            ?? V2SessionsBarPreferences.showsPulseDefault
        let artifacts = defaults.object(forKey: V2SessionsBarPreferences.showsArtifactsKey) as? Bool
            ?? V2SessionsBarPreferences.showsArtifactsDefault
        let inbox = defaults.object(forKey: V2SessionsBarPreferences.showsInboxKey) as? Bool
            ?? V2SessionsBarPreferences.showsInboxDefault
        let pages = defaults.object(forKey: V2SessionsBarPreferences.showsPagesKey) as? Bool
            ?? V2SessionsBarPreferences.showsPagesDefault
        let showsProjectsPage = projects
            && defaults.string(forKey: V2ChatsView.presentationKey) == "projects"
        return V2SessionsBarControls(
            profiles: profiles,
            showsProjects: projects,
            showsPulse: pulseAvailable && pulse,
            showsArtifacts: artifacts,
            showsInbox: inboxAvailable && inbox,
            showsPages: pagesAvailable && pages,
            presentation: showsProjectsPage ? .projects : .sessions
        )
    }
}
