//
//  AppState+ProjectProfiles.swift
//  Conduit
//
//  A project's page gathers every profile's chats in its folder (issue
//  1761): the same folder is a separate project in each profile's
//  projects.db, read through that profile.
//

import Foundation

/// What a project page read from the other profiles: each profile's match
/// (nil when it has none, so it isn't looked for again) and their chats.
struct ProjectOtherProfilesRead: Equatable {
    var matches: [String: String?]
    var parts: [ProjectProfileLanes]
    /// The profiles whose read failed: the page keeps what it showed of
    /// them, as All does.
    var failed: Set<String> = []
}

extension ProjectOtherProfilesRead {
    /// `outcomes[i]` is `others[i]`'s answer, whichever finished first: the
    /// lanes follow `others`' order, a match looked up replaces the kept
    /// one (`.some(nil)` forgets it), and a failed profile is named.
    init(folding outcomes: [ProjectProfileRead], of others: [String], known: [String: String?]) {
        var matches = known
        var parts: [ProjectProfileLanes] = []
        var failed: Set<String> = []
        for (profile, outcome) in zip(others, outcomes) {
            if let match = outcome.match { matches[profile] = .some(match) }
            if outcome.failed { failed.insert(profile) }
            if let part = outcome.part { parts.append(part) }
        }
        self.init(matches: matches, parts: parts, failed: failed)
    }
}

extension AppState {
    /// The profiles a project's page gathers besides its own: the ones All
    /// lists (Show in All), with two or more profiles on the dashboard.
    func projectPageProfiles(besides owner: String) -> [String] {
        guard AllProfilesChats.isAvailable(profiles: profiles) else { return [] }
        return allProfilesIncluded.filter { !Self.profilesMatch($0, owner) }
    }

    /// Projects under All: every profile All lists, one row a project, the
    /// profile in use's from its own read (`ProjectAcrossProfiles.listing`).
    /// With only the profile in use listed, its own list.
    var allProfilesProjectListing: [ProjectSummary] {
        let included = allProfilesIncluded
        let inUse = activeProfile
        guard included.count > 1 || !included.contains(where: { Self.profilesMatch($0, inUse) }) else { return projects }
        let reads = included.compactMap { profile -> ProjectAcrossProfiles.ProfileProjects? in
            if Self.profilesMatch(profile, inUse) {
                return ProjectAcrossProfiles.ProfileProjects(profile: profile, projects: projects)
            }
            return shownBot.otherProfilesProjects[profile].map {
                ProjectAcrossProfiles.ProfileProjects(profile: profile, projects: $0)
            }
        }
        return ProjectAcrossProfiles.listing(reads, inUse: inUse)
    }

    /// Reads Projects under All: the profile in use's list as usual, and
    /// the other listed profiles' at the same time. One that fails keeps
    /// what it listed; a new connection starts them afresh. Only the newest
    /// read writes, and a newer one cancels an older one's reads.
    func refreshAllProfilesProjects() async {
        guard let client else { return }
        let inUse = activeProfile
        let others = allProfilesIncluded.filter { !Self.profilesMatch($0, inUse) }
        shownBot.otherProfilesProjectsGeneration &+= 1
        let generation = shownBot.otherProfilesProjectsGeneration
        if shownBot.otherProfilesProjectsClient != ObjectIdentifier(client) {
            shownBot.otherProfilesProjects = [:]
            shownBot.otherProfilesProjectsClient = ObjectIdentifier(client)
        }
        shownBot.otherProfilesProjectsReads.forEach { $0.cancel() }
        let reads = others.map { profile in
            Task { @MainActor () -> [ProjectSummary]? in
                try? await client.projects(inProfile: profile)
            }
        }
        shownBot.otherProfilesProjectsReads = reads
        shownBot.otherProfilesProjectsReading = !others.isEmpty
        await loadProjects(using: client, profile: inUse)
        var answers: [[ProjectSummary]?] = []
        for read in reads { answers.append(await read.value) }
        // A newer read's answers stand: an older one landing after it
        // writes nothing.
        guard generation == shownBot.otherProfilesProjectsGeneration else { return }
        shownBot.otherProfilesProjectsReads = []
        shownBot.otherProfilesProjectsReading = false
        guard self.client === client, Self.profilesMatch(activeProfile, inUse) else { return }
        var failed = Set<String>()
        var lastReadFailed = Set<String>()
        for (profile, answer) in zip(others, answers) {
            if let answer {
                shownBot.otherProfilesProjects[profile] = answer
            } else {
                lastReadFailed.insert(profile)
                if shownBot.otherProfilesProjects[profile] == nil { failed.insert(profile) }
            }
        }
        shownBot.otherProfilesProjectsFailed = failed
        shownBot.otherProfilesProjectsLastReadFailed = lastReadFailed
    }

    /// Projects under All is loading until every listed profile's read
    /// settles, so an empty profile in use doesn't show "No Projects"
    /// while the others are still on their way.
    var allProfilesProjectsLoading: Bool {
        projectsLoading || shownBot.otherProfilesProjectsReading
    }

    /// Whether the projects shown come from Hermes' newest read of every
    /// profile they list: not the saved list's seed, nor rows a failed
    /// refresh kept. Under All, only the profiles All lists count (the one
    /// in use may be left out).
    var shownProjectsReadFromHermes: Bool {
        let ownRead = !projectsSeededFromSavedList && !projectsLastReadFailed
        guard isAllProfilesChatsOn else { return ownRead }
        let inUse = activeProfile
        return allProfilesIncluded.allSatisfy { profile in
            if Self.profilesMatch(profile, inUse) { return ownRead }
            return shownBot.otherProfilesProjects[profile] != nil
                && !shownBot.otherProfilesProjectsLastReadFailed.contains(profile)
        }
    }

    /// Projects under All failed when the profile in use's read did, or
    /// another listed profile's did with no rows kept.
    var allProfilesProjectsLoadFailed: Bool {
        projectsLoadFailed || !shownBot.otherProfilesProjectsFailed.isEmpty
    }

    /// A project's chats in `owner`, the profile the page opened in, which
    /// a tap on another profile's chat switches away from.
    func loadProjectSessions(_ project: ProjectSummary, inProfile owner: String) async -> ProjectSessionDetail? {
        if Self.profilesMatch(owner, activeProfile) { return await loadProjectSessions(project) }
        guard let client, supportsProjects else { return nil }
        let detail = try? await client.projectSessions(project.id, inProfile: owner)
        // An answer through a connection since replaced shows nothing.
        guard self.client === client else { return nil }
        return withoutGuestPrivateLanes(detail)
    }

    /// The same project in each of `others`, and its chats there. `known`
    /// holds the matches an earlier read found, so a profile's projects are
    /// read once a page; a profile without one is looked at again on each
    /// read, as the project may have been made since, and so is one whose
    /// kept project stops answering. A profile that can't answer is left out; nil when the connection changed under the read.
    /// The profiles are read together, not one after another, and their
    /// lanes come back in `others`' order (issue 1966).
    func loadProject(
        _ project: ProjectSummary,
        inProfiles others: [String],
        known: [String: String?]
    ) async -> ProjectOtherProfilesRead? {
        guard let client, supportsProjects else { return nil }
        let reads = others.map { profile in
            Task { @MainActor [weak self] () -> ProjectProfileRead in
                guard let self else { return ProjectProfileRead(failed: true) }
                return await self.readProject(project, inProfile: profile, kept: known[profile] ?? nil, client: client)
            }
        }
        let outcomes = await withTaskCancellationHandler {
            var outcomes: [ProjectProfileRead] = []
            for read in reads { outcomes.append(await read.value) }
            return outcomes
        } onCancel: {
            reads.forEach { $0.cancel() }
        }
        guard self.client === client, !Task.isCancelled else { return nil }
        return ProjectOtherProfilesRead(folding: outcomes, of: others, known: known)
    }

    /// One profile's part of `loadProject`.
    private func readProject(
        _ project: ProjectSummary,
        inProfile profile: String,
        kept: String?,
        client: HermesClient
    ) async -> ProjectProfileRead {
        var read = ProjectProfileRead()
        let projectID: String?
        if let kept {
            projectID = kept
        } else {
            guard let listed = try? await client.projects(inProfile: profile) else {
                read.failed = true
                return read
            }
            projectID = ProjectAcrossProfiles.match(project, in: listed)?.id
            read.match = .some(projectID)
        }
        guard let projectID, !Task.isCancelled else { return read }
        guard let detail = try? await client.projectSessions(projectID, inProfile: profile) else {
            // A kept project that no longer answers is looked for again
            // on the next read: it may have been deleted or remade.
            read.match = .some(nil)
            read.failed = true
            return read
        }
        let hidden = activeDashboardID.flatMap { guestPrivateSessions[$0] } ?? []
        let lanes = detail.lanes.compactMap { lane -> ProjectSessionLane? in
            var lane = lane
            lane.sessions = otherProfileRowsShown(lane.sessions).filter { !GuestsClient.isPrivate($0, in: hidden) }
            return lane.sessions.isEmpty ? nil : lane
        }
        read.part = ProjectProfileLanes(profile: profile, lanes: lanes)
        return read
    }
}

/// One profile's answer to a project page's read: its match when the read
/// looked one up (`.some(nil)`: none), whether it failed, and its lanes.
struct ProjectProfileRead {
    var match: String?? = nil
    var failed = false
    var part: ProjectProfileLanes? = nil
}
