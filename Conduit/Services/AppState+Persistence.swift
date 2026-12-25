//
//  AppState+Persistence.swift
//  Conduit
//
//  Moved out of AppState.swift (issue 828): Persistence; Offline chat cache
//  (#99).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Persistence

    /// This AppState's defaults, for its extensions in other files.
    var appDefaults: UserDefaults { defaults }

    /// Who keeps a sharing destination's plugin up to date: the active
    /// dashboard's answer, or what another saved dashboard last reported.
    func pluginManagedBy(forDashboard id: UUID?) -> String? {
        guard let id, id != activeDashboardID else { return PluginUpdateAsk.managedBy }
        return NotifierPluginStatus.Remembered.managedBy(for: id, in: defaults)
    }

    /// Kept outside ChatResumeStore on purpose: the return surface is a
    /// presentation preference, not part of the resume schema.
    static let chatReturnSurfaceKey = "conduit.chatReturnSurface.v1"

    /// Shared with the saved-dashboard migration (which relabels a legacy
    /// URL identity to the dashboard UUID), so it is a static.
    static let chatResumeServerIdentityKey = "conduit.chatResumeServerIdentity.v1"

    static let maximumRememberedVoiceJobSessions = 200

    /// The id a review summary is saved under: the open chat's durable id
    /// when Hermes confirmed one, else its row's stored id, else the open id.
    /// The event's runtime id is replaced on the next resume, and the scroll
    /// identity's canonical id can still be the chat open before a new one.
    /// Never a row found through its alternate ids, which another row can
    /// share: a runtime key Hermes confirms later still matches.
    func reviewRecordSessionID(eventSessionId: String) -> String {
        guard let active = activeSessionId, !active.isEmpty else { return eventSessionId }
        if let durable = confirmedDurableSessionID(forRuntime: active) { return durable }
        // Only a row that alone names the chat, in this profile: two rows
        // claiming it are not settled by list order.
        if let key = ChatScrollIdentityNormalization.sessionID(active) {
            let rows = (activeProfileSessions + activeProfileCronSessions).filter { row in
                [row.id, row.storedSessionId].contains { ChatScrollIdentityNormalization.sessionID($0) == key }
            }
            if rows.count == 1, let row = rows.first,
               let id = ChatScrollIdentityNormalization.sessionID(row.storedSessionId)
                ?? ChatScrollIdentityNormalization.sessionID(row.id) {
                return id
            }
        }
        if let stored = ChatScrollIdentityNormalization.sessionID(voiceSessionAliases.storedID(forRuntime: active)) {
            return stored
        }
        return ChatScrollIdentityNormalization.sessionID(active) ?? active
    }

    /// The durable id Hermes confirmed for a chat's runtime id: a Bot Chat's
    /// mapping is under the bot's profile, and the dashboard's is tried too.
    /// The durable id Hermes confirmed for a runtime id in `profile`.
    func confirmedDurableSessionID(forRuntime sessionId: String, profile: String) -> String? {
        conversationIdentityIndex.durableID(forRuntime: sessionId, profile: profile)
    }

    func confirmedDurableSessionID(forRuntime sessionId: String) -> String? {
        botConversationProfile(for: sessionId)
            .flatMap { conversationIdentityIndex.durableID(forRuntime: sessionId, profile: $0) }
            ?? conversationIdentityIndex.durableID(forRuntime: sessionId, profile: activeProfile)
    }

    /// Whether a saved review belongs to the open chat: its key is one of the
    /// chat's own ids, or a runtime id Hermes confirmed as one of them. Never
    /// the scroll identity's aliases or a reconciliation's ids, which keep the
    /// previous chat's ids after a new chat and pinned its reviews there.
    /// A saved local note (`LocalChatNoteRecord`) belongs to a chat by the
    /// same rule.
    private func savedRecordBelongs(sessionId: String, toOwnIDs ownIDs: Set<String>) -> Bool {
        if let key = ChatScrollIdentityNormalization.sessionID(sessionId), ownIDs.contains(key) {
            return true
        }
        guard let durable = ChatScrollIdentityNormalization.sessionID(
            confirmedDurableSessionID(forRuntime: sessionId)
        ) else { return false }
        return ownIDs.contains(durable)
    }

    func mergeCachedReviews(into history: [ChatMessage], sessionId: String) -> [ChatMessage] {
        let ownIDs = chatOwnSessionIDs(for: sessionId)
        let records = cachedReviews().filter {
            $0.profile == activeProfile && savedRecordBelongs(sessionId: $0.sessionId, toOwnIDs: ownIDs)
        }
        guard !records.isEmpty else { return history }
        var reviews: [ChatMessage] = []
        // Dedup by record id, not by activity: with Hermes' default
        // `display.memory_notifications: on` every review reads the same
        // generic "Memory updated", and each one is its own event. A review
        // the TRANSCRIPT already carries (older gateways persisted the
        // "💾 Self-improvement review:" line) is the same event, so a cached
        // record repeating one of those is skipped, one cached record per
        // transcript row so identically worded reviews are not collapsed.
        var transcriptReviews = history.compactMap { message in
            message.id.hasPrefix("review-summary-") ? nil : message.review
        }
        for record in records where !history.contains(where: { $0.id == record.id }) {
            if let match = transcriptReviews.firstIndex(of: record.activity) {
                transcriptReviews.remove(at: match)
                continue
            }
            reviews.append(ChatMessage(
                id: record.id,
                role: .system,
                content: record.activity.summary,
                timestamp: record.timestamp,
                review: record.activity
            ))
        }
        return Self.placingReviews(reviews, into: history)
    }

    /// Saved review rows put among Hermes' rows by time, leaving Hermes'
    /// order as it is: each review goes before the first row timed after it.
    /// Hermes times its rows in epoch seconds and Conduit its reviews as ISO
    /// dates, so both are read the way the chat reads a row's time. Sorting
    /// the whole transcript by an ISO-only read used to put every saved
    /// review after the newest message (issue #1549). A row with no time it
    /// can read never decides a review's place. A review's time is the
    /// phone's clock and a row's the host's, so a host clock that is off
    /// moves a review by as much (an open gap in the feature map: Hermes'
    /// review event carries no time of its own).
    static func placingReviews(_ reviews: [ChatMessage], into history: [ChatMessage]) -> [ChatMessage] {
        guard !reviews.isEmpty else { return history }
        // Parse each timestamp once: a long chat resumes with every row.
        let historyDates = history.map { MessageTimestampFormatter.date(from: $0.timestamp) }
        // Reviews saved in the same second keep the order they were saved in.
        let placed = reviews.enumerated()
            .map { (message: $1, date: MessageTimestampFormatter.date(from: $1.timestamp) ?? .distantFuture, order: $0) }
            .sorted { ($0.date, $0.order) < ($1.date, $1.order) }
        var merged: [ChatMessage] = []
        merged.reserveCapacity(history.count + reviews.count)
        var next = 0
        for (index, message) in history.enumerated() {
            if let date = historyDates[index] {
                while next < placed.count, placed[next].date < date {
                    merged.append(placed[next].message)
                    next += 1
                }
            }
            merged.append(message)
        }
        merged.append(contentsOf: placed[next...].map(\.message))
        return merged
    }

    /// The chat with its saved review rows placed again, after Load earlier
    /// put older rows above a review that sat at the start of the newest
    /// page. Nil when no review moves.
    static func replacingSavedReviews(in messages: [ChatMessage]) -> [ChatMessage]? {
        let isSaved = { (message: ChatMessage) in message.id.hasPrefix("review-summary-") }
        let reviews = messages.filter(isSaved)
        guard !reviews.isEmpty else { return nil }
        let placed = placingReviews(reviews, into: messages.filter { !isSaved($0) })
        return placed.map(\.id) == messages.map(\.id) ? nil : placed
    }

    /// The chat's own notes (slash command output, /btw and /background
    /// answers) saved for it, put back into a transcript rebuilt from
    /// Hermes' rows, which never hold them (issue 3394): a chat opened again,
    /// from the list or after another chat, keeps them as a refresh of the
    /// open chat does (`keepingLocalNotes`). Placed among the rows by time,
    /// as saved reviews are. A note the transcript already shows (carried by
    /// `keepingLocalNotes`, same id) or that a row already says (a system
    /// row with the same text) isn't added again.
    func mergeLocalNotes(into history: [ChatMessage], sessionId: String) -> [ChatMessage] {
        let records = cachedLocalNotes()
        guard !records.isEmpty else { return history }
        let ownIDs = chatOwnSessionIDs(for: sessionId)
        let shownIDs = Set(history.map(\.id))
        let bot = ChatResumeStore.rpcProfileName(botChatCopyOwner(openAs: sessionId))
        let rowTexts = Set(history.lazy.filter { $0.role == .system }.map(\.content))
        let notes = records
            .filter { record in
                record.profile == activeProfile
                    && localNoteBelongsToDashboard(record, dashboardID: activeDashboardID)
                    && record.matchesNoticeOwner(bot)
                    && !shownIDs.contains(record.id)
                    && !rowTexts.contains(record.content)
                    && savedRecordBelongs(sessionId: record.sessionId, toOwnIDs: ownIDs)
            }
            .map { record in
                ChatMessage(
                    id: record.id,
                    role: .system,
                    content: record.content,
                    rawContent: record.detail,
                    timestamp: record.timestamp,
                    author: nil,
                    displayKind: record.displayKind
                )
            }
        return Self.placingReviews(notes, into: history)
    }

    /// The chat's "Voice call" markers for calls started from it.
    func mergeVoiceCallMarkers(into history: [ChatMessage], sessionId: String) -> [ChatMessage] {
        mergeVoiceCallMarkers(into: history, sessionId: sessionId, window: persistedTranscriptWindow)
    }

    /// With the paging window the history stands in: while it has older
    /// pages to load, a call from before the loaded rows waits for its page
    /// (#3196). Load earlier passes the window it's about to publish, and a
    /// transcript no window describes (a compression's) passes none.
    func mergeVoiceCallMarkers(
        into history: [ChatMessage], sessionId: String, window: PersistedTranscriptWindowState?
    ) -> [ChatMessage] {
        let lowerBound = window?.canLoadEarlier == true
            ? PersistedTranscriptWindow.timestampLowerBound(in: history) : nil
        let ownIDs = chatOwnSessionIDs(for: sessionId)
        var openIDs = ownIDs
        if let call = voiceCallSessionID(ownIDs: ownIDs) { openIDs.insert(call) }
        // A compressed chat is every id it has had: its calls are linked to
        // the newest, and it may be open under an earlier one.
        let chatIDs = ownIDs.reduce(into: ownIDs) { ids, id in ids.formUnion(voiceChatChains[id] ?? []) }
        // A chat's calls are its own profile's, whichever profile made
        // them: a Bot Chat's are its bot's, also when the bot is the
        // workspace and the call was made from another.
        return voiceCallChatLinks.merge(
            into: history,
            chatIDs: chatIDs,
            openIDs: openIDs,
            profile: activeProfile,
            chatProfile: persistedTailProfile(for: sessionId),
            loadedAfter: lowerBound
        )
    }

    /// The open chat's own ids, for its call cards and Resume Call: the id,
    /// the durable id Hermes confirmed for it, and its row's id and stored
    /// id. Never the scroll identity's aliases or a reconciliation's ids:
    /// a new chat, or one opened from another, keeps the previous chat's
    /// ids there, and that chat's calls would show in this one.
    /// `includingCronRuns` false leaves the Cron rows out: another
    /// dashboard's chat, whose rows are its own while the Cron rows are the
    /// screen's (3141's review).
    func chatOwnSessionIDs(for sessionId: String, includingCronRuns: Bool = true) -> Set<String> {
        // An opened saved chat resumes under a new runtime id the list may
        // not show yet; the resume (or the create) recorded its durable id.
        let durable = confirmedDurableSessionID(forRuntime: sessionId)
        let seeds = [sessionId, durable, voiceSessionAliases.storedID(forRuntime: sessionId)].compactMap { $0 }
        // The chat's header, composer and call cards ask several times per
        // publish; the answer only changes with the seeds or the catalog.
        let key = ChatOwnSessionIDsKey(
            seeds: seeds,
            sessionsRevision: sessionsRevision,
            cronSessionsRevision: cronSessionsRevision
        )
        // A few entries: the header asks by the open id and by its row's.
        // Another dashboard's scope reads its own rows: the cache follows
        // only the screen's list.
        let cacheable = actingOnRuntimeOnScreen && includingCronRuns
        if cacheable, let cached = chatOwnSessionIDsCache[key] { return cached }
        let ids = Self.ownSessionIDs(for: seeds, in: includingCronRuns ? sessions + cronSessions : sessions)
        guard cacheable else { return ids }
        if chatOwnSessionIDsCache.count >= 8 { chatOwnSessionIDsCache.removeAll() }
        chatOwnSessionIDsCache[key] = ids
        return ids
    }

    struct ChatOwnSessionIDsKey: Hashable {
        let seeds: [String]
        let sessionsRevision: Int
        let cronSessionsRevision: Int
    }

    /// The open chat's row in the session list, for the chat title's
    /// touch-and-hold menu. A cron run is found among the Cron rows and gets
    /// the same menu its row has there (#512; no Move to Project). Nil for a
    /// room, an offline copy, a Bot Chat or a workstream's chat (no row of its own), or a new chat
    /// Hermes hasn't listed yet. A reopened chat runs under a
    /// runtime id its row may not name yet, so the row is found through the
    /// chat's own ids and handed back carrying the open id too: rename,
    /// archive and delete then reach the open chat as well.
    var activeChatSessionSummary: SessionSummary? {
        guard let sessionId = activeChatRowSessionID else { return nil }
        let ownIDs = chatOwnSessionIDs(for: sessionId)
        let durable = conversationIdentityIndex.durableID(forRuntime: sessionId, profile: activeProfile)
        // The chat's header reads this several times per publish, and the
        // match walks every row of the profile, its cron runs included.
        let key = ActiveChatSessionSummaryKey(
            rows: ActiveProfileSessionsKey(
                sessionsRevision: sessionsRevision,
                profile: activeProfile,
                botOwnershipGeneration: botOwnershipGeneration,
                workstreamsGeneration: botWork.workstreamsGeneration
            ),
            cronSessionsRevision: cronSessionsRevision,
            sessionId: sessionId,
            ownIDs: ownIDs,
            durable: durable
        )
        let cacheable = actingOnRuntimeOnScreen
        if cacheable, let cached = activeChatSessionSummaryCache, cached.key == key { return cached.row }
        let row = activeChatSessionSummary(sessionId: sessionId, ownIDs: ownIDs, durable: durable)
        if cacheable { activeChatSessionSummaryCache = (key, row) }
        return row
    }

    /// The open chat's id when it can have a row of its own: not while an
    /// offline copy is on screen (the title is that copy's, which can be
    /// another chat than the active id), nor a room, a new chat or a Bot Chat.
    private var activeChatRowSessionID: String? {
        guard activeRoomSurface == nil, offlineChatPresentation == nil, !showsPendingNewChat,
              let sessionId = activeSessionId, !sessionId.isEmpty,
              botConversationProfile(for: sessionId) == nil else { return nil }
        return sessionId
    }

    /// `activeChatSessionSummary` without its cache, whose key follows only
    /// the screen's list: for another dashboard's chat, read in its scope,
    /// without cron runs, which never open in place and aren't that
    /// runtime's (the screen dashboard's would join it, #3141).
    func uncachedActiveChatSessionSummary(includingCronRuns: Bool = true) -> SessionSummary? {
        guard let sessionId = activeChatRowSessionID else { return nil }
        return activeChatSessionSummary(
            sessionId: sessionId,
            ownIDs: chatOwnSessionIDs(for: sessionId, includingCronRuns: includingCronRuns),
            durable: conversationIdentityIndex.durableID(forRuntime: sessionId, profile: activeProfile),
            includingCronRuns: includingCronRuns
        )
    }

    struct ActiveChatSessionSummaryKey: Equatable {
        let rows: ActiveProfileSessionsKey
        let cronSessionsRevision: Int
        let sessionId: String
        let ownIDs: Set<String>
        let durable: String?
    }

    func activeChatSessionSummary(
        sessionId: String,
        ownIDs: Set<String>,
        durable: String?,
        includingCronRuns: Bool = true
    ) -> SessionSummary? {
        let rows = [activeProfileSessions, includingCronRuns ? activeProfileCronSessions : []].joined()
        // This row drives rename, archive and delete, so it is never picked
        // by list order: two rows matching the chat's own ids are settled
        // by the stored id its resume recorded, else neither is used. An
        // alternate id, which rows can share, only counts when exactly one
        // row lists it.
        let ownMatches = rows.filter { candidate in
            !ownIDs.isDisjoint(with: [candidate.id, candidate.storedSessionId].compactMap {
                ChatScrollIdentityNormalization.sessionID($0)
            })
        }
        let alternateMatches = rows.filter { $0.alternateIds.contains(sessionId) }
        let match: SessionSummary?
        if ownMatches.count == 1 {
            match = ownMatches.first
        } else if ownMatches.count > 1 {
            if let durable {
                let durableMatches = ownMatches.filter { $0.id == durable || $0.storedSessionId == durable }
                match = durableMatches.count == 1 ? durableMatches.first : nil
            } else {
                match = nil
            }
        } else {
            match = alternateMatches.count == 1 ? alternateMatches.first : nil
        }
        guard var row = match else { return nil }
        if row.id != sessionId, !row.alternateIds.contains(sessionId) {
            row.alternateIds.append(sessionId)
        }
        return row
    }

    /// The ids a pending screenshot's chat is known by: its own ids, so it
    /// is still found when the chat is reopened under a new runtime id.
    func screenshotChatIDs(for sessionId: String) -> Set<String> {
        chatOwnSessionIDs(for: sessionId)
    }

    /// The ids a call from Hermes' chat is known by (#449), so its spoken
    /// answers reach cards in that chat only.
    func hermesCallChatIDs(for sessionId: String) -> Set<String> {
        chatOwnSessionIDs(for: sessionId)
    }

    static func ownSessionIDs(for sessionId: String, in rows: [SessionSummary]) -> Set<String> {
        ownSessionIDs(for: [sessionId], in: rows)
    }

    /// The ids plus the id and stored id of each row they name, never a
    /// row's alternate ids, which another row can share.
    static func ownSessionIDs(for seeds: [String], in rows: some Sequence<SessionSummary>) -> Set<String> {
        var ids = Set(seeds)
        for row in rows where seeds.contains(row.id) || row.storedSessionId.map(seeds.contains) == true {
            ids.insert(row.id)
            if let stored = row.storedSessionId { ids.insert(stored) }
        }
        return Set(ids.compactMap { ChatScrollIdentityNormalization.sessionID($0) })
    }

    /// The call a chat's "Voice call" marker opens.
    func voiceCallLink(markerID: String) -> VoiceCallChatLink? {
        voiceCallChatLinks.link(markerID: markerID)
    }

    /// Whether a listed chat has a call kept with it or started from it,
    /// for the Voice filter: one look at the links per filter pass.
    func voiceCallChatFilter() -> (SessionSummary) -> Bool {
        let ids = voiceCallChatLinks.chatIDs(profile: activeProfile)
        guard !ids.isEmpty else { return { _ in false } }
        return { session in session.nestingIDs.contains { ids.contains($0) } }
    }

    /// The calls the host keeps with this profile's chats, from every
    /// device: their chats get the call cards and are listed under Voice
    /// here too (a call's link used to live only on the device that made it).
    /// `chatProfile` is the bot whose profile answered: a Bot Chat's calls
    /// are kept there, and the catalog doesn't list its chat.
    /// `chains` are the ids each compressed chat among them has had.
    func adoptHostChatCalls(_ calls: [VoiceHostChatCall], chains: [[String]] = [], profile: String,
                            chatProfile: String? = nil) {
        var chained = false
        for chain in chains {
            let ids = Set(chain)
            for id in ids where voiceChatChains[id] != ids {
                voiceChatChains[id] = ids
                chained = true
            }
        }
        let listed = profile == activeProfile && chatProfile == nil ? sessions : []
        let adopted = voiceCallChatLinks.adopt(calls, profile: profile, chatProfile: chatProfile) { chatID in
            listed.first { $0.nestingIDs.contains(chatID) }?.title
        }
        if adopted {
            voiceCallChatLinks.store(in: defaults)
            voiceCallChatLinksRevision &+= 1
        }
        guard adopted || chained else { return }
        showVoiceCallMarkersInOpenChat(profile: profile)
    }

    /// The open chat's history with any call cards it lacks, at once.
    private func showVoiceCallMarkersInOpenChat(profile: String) {
        guard profile == activeProfile, let sessionID = activeSessionId else { return }
        let merged = mergeVoiceCallMarkers(into: messages, sessionId: sessionID)
        // A card can move without the count changing.
        guard merged != messages else { return }
        messages = merged
        cacheMessagePresentation()
    }

    /// A call attached to a chat was saved: the chat gets its marker, at
    /// once when it's on screen.
    /// `callSessionID` is empty for a call kept with its chat, `chatID`
    /// the chat it was kept with.
    func linkVoiceCall(_ attachment: VoiceCallAttachment, callSessionID: String, chatID: String? = nil, profile: String) {
        let runtimeID = attachment.thread.runtimeSessionID
        let storedID = chatID ?? storedChatID(for: attachment.thread, profile: profile)
        learnVoiceSessionAlias(runtimeID: runtimeID, storedID: storedID)
        let link = VoiceCallChatLink(
            callID: attachment.callID,
            callSessionID: callSessionID,
            chatRuntimeSessionID: runtimeID,
            chatStoredSessionID: storedID,
            chatTitle: attachment.thread.title,
            profile: profile,
            startedAt: attachment.startedAt,
            endedAt: attachment.endedAt ?? Date(),
            resumed: attachment.resumed,
            chatProfile: attachment.thread.profile
        )
        voiceCallChatLinks.add(link)
        voiceCallChatLinks.store(in: defaults)
        voiceCallChatLinksRevision &+= 1
        showVoiceCallMarkersInOpenChat(profile: profile)
    }

    /// An unattached call took its first job's chat as its own (#1250): the
    /// call is kept with that chat, as one started there is, so the chat
    /// gets its call marker and Resume Call goes back to it. The chat is the
    /// call's now, not one of its jobs. Called again once the chat's stored
    /// id turns up.
    func keepVoiceCallWithAdoptedChat(_ thread: VoiceThreadTarget) {
        // A call from a long chat stays its home's: the chat its first
        // request made is its side chat (notifier issue 1247). A scheduled
        // run's call takes that chat as its own (issue 4376).
        if voiceBackgroundJobSupervisor.sideChatHome != nil, !voiceBackgroundJobSupervisor.sideChatHomeTakesNoTurns {
            // Local Live makes its side chat without a job: keep it for the
            // Bot Chat's coordinator once, as a job's keep() does (#1785).
            voiceBackgroundJobSupervisor.noteAdoptedSideChat(thread)
            noteVoiceCallSideChat(thread)
            return
        }
        let ids = [thread.runtimeSessionID, thread.storedSessionID].compactMap { $0 }.filter { !$0.isEmpty }
        // The call's profile, which may not be the one on screen now.
        let callProfile = voiceCallProfile
        if var remembered = voiceJobSessionIDsByProfile[callProfile], remembered.contains(where: { ids.contains($0) }) {
            remembered.removeAll { ids.contains($0) }
            voiceJobSessionIDsByProfile[callProfile] = remembered
            persistVoiceJobSessions()
        }
        guard let recorder = voiceCallRecorder else { return }
        captureVoiceCall()
        // Its line in the saved call says where the request went now.
        if let job = voiceBackgroundJobSupervisor.jobs.first(where: { $0.id == voiceBackgroundJobSupervisor.callChatJobID }) {
            let line = Self.voiceThreadTurnNote(job, thread: thread)
            for sessionID in [job.storedSessionID, job.runtimeSessionID, nil] {
                recorder.replaceNote(Self.voiceJobStartedNote(title: job.title, sessionID: sessionID), with: line)
            }
            // Once the chat's stored id is learned, the line links to it.
            var earlier = thread
            earlier.storedSessionID = nil
            let runtimeLine = Self.voiceThreadTurnNote(job, thread: earlier)
            if runtimeLine != line { recorder.replaceNote(runtimeLine, with: line) }
        }
        recorder.jobSessionIDs.removeAll { ids.contains($0) }
        let key = voiceHistoryKey(profile: recorder.profile)
        for id in ids { voiceSessionTagsByKey[key]?[id] = nil }
        if voiceCallAttachment?.callID == recorder.callID {
            voiceCallAttachment?.thread = thread
        } else {
            voiceCallAttachment = VoiceCallAttachment(
                thread: thread, callID: recorder.callID,
                startedAt: voiceBackgroundJobSupervisor.liveCallStartedAt ?? Date(),
                resumed: recorder.sessionID != nil
            )
        }
        checkpointVoiceCall(recorder)
    }

    /// The side chat a call from a long chat runs its requests in: the
    /// call stays kept with its home, whose save names the side chat so the
    /// host recaps the call there, and the side chat stays one of the call's
    /// jobs, filed under the home and archived once answered (#1445).
    func noteVoiceCallSideChat(_ thread: VoiceThreadTarget) {
        // Kept for the home's next call, saved or not.
        noteCallSideChatInUse(thread)
        guard let recorder = voiceCallRecorder else { return }
        let ids = [thread.storedSessionID, thread.runtimeSessionID].compactMap { $0 }.filter { !$0.isEmpty }
        guard let id = ids.first else { return }
        recorder.sideChatID = id
        // On the call's profile it's tagged with the call's jobs; a Bot
        // Chat's side chat is on its bot, tagged there once the call is
        // saved (tagVoiceCallSideChat).
        if recorder.chatProfile == nil {
            for id in ids where !recorder.jobSessionIDs.contains(id) { recorder.jobSessionIDs.append(id) }
        }
        checkpointVoiceCall(recorder)
    }

    /// A Bot Chat's side chat, filed under its chat in the bot's profile
    /// once the call is saved there: the bot's tags are where its rows nest
    /// and where the plugin looks to archive it.
    func tagVoiceCallSideChat(_ sideChatID: String?, chatID: String?, chatProfile: String?, title: String?) {
        guard let sideChatID, !sideChatID.isEmpty, let chatID, let chatProfile else { return }
        tagVoiceSessions([sideChatID], kind: .job, parentID: chatID, parentTitle: title, profile: chatProfile)
    }

    /// The chat's durable id: a chat new at the call's start may only have
    /// its stored id later.
    private func storedChatID(for thread: VoiceThreadTarget, profile: String) -> String? {
        let runtimeID = thread.runtimeSessionID
        // The catalog lists the active profile's chats: a Bot Chat isn't one.
        let listed = (thread.profile ?? profile) == activeProfile
        return thread.storedSessionID.flatMap { $0.isEmpty ? nil : $0 }
            ?? (listed ? sessions.first(where: { $0.id == runtimeID || $0.alternateIds.contains(runtimeID) })?.storedSessionId.flatMap { $0.isEmpty ? nil : $0 } : nil)
            ?? conversationIdentityIndex.durableID(forRuntime: runtimeID, profile: thread.profile ?? profile)
    }

    /// The chat a call on `profile` is kept with (#556): its stored id. A
    /// Bot Chat's is in the bot's profile, where its calls are kept too
    /// (`voiceCallChatProfile`).
    func voiceCallChatID(for thread: VoiceThreadTarget, profile: String) -> String? {
        storedChatID(for: thread, profile: thread.profile ?? profile)
    }

    /// The profile a call on `profile` kept with `thread` is saved to, when
    /// it isn't `profile`: a Bot Chat's bot.
    static func voiceCallChatProfile(for thread: VoiceThreadTarget, profile: String) -> String? {
        guard let bot = thread.profile, !bot.isEmpty, bot != profile else { return nil }
        return bot
    }

    /// Whether a call starting now goes on as the last call kept with a
    /// chat: same chat and profile, started again within the reconnect
    /// window.
    /// `runtimeID`: the new call's chat's runtime id, which names the same
    /// chat as `lastRuntimeID` when the stored id isn't known at its start:
    /// the hang-up learned it into another dashboard's kept runtime since
    /// dropped, or it is the runtime id itself, which the identity index
    /// doesn't record (issue 4520). A stored id known to differ is another
    /// chat, whatever the runtime id (two chats can share one).
    /// By the runtime id alone, the chats' own profiles match too (a Bot
    /// Chat's bot, nil for the workspace's): the screen's profile is the
    /// workspace's for both.
    static func continuesChatCall(lastChatID: String, lastProfile: String, endedAt: Date, chatID: String?, profile: String, now: Date,
                                  lastRuntimeID: String? = nil, runtimeID: String? = nil,
                                  lastChatProfile: String? = nil, chatProfile: String? = nil,
                                  lastDashboard: String? = nil, dashboard: String? = nil,
                                  sameHermes: Bool = false) -> Bool {
        guard profile == lastProfile else { return false }
        if let chatID {
            guard chatID == lastChatID else { return false }
        } else {
            // A runtime id is one Hermes host's: on another dashboard it may
            // name another chat, unless that dashboard is the same Hermes
            // saved twice (`sameHermes`, combinedHermesTwins).
            guard let runtimeID, !runtimeID.isEmpty, runtimeID == lastRuntimeID,
                  chatProfile == lastChatProfile, dashboard == lastDashboard || sameHermes else { return false }
        }
        let gap = now.timeIntervalSince(endedAt)
        return gap >= 0 && gap <= chatCallReconnectWindow
    }

    func persistReview(_ record: ReviewSummaryRecord) {
        // Append-only by design: every review is its own row (the default
        // mode repeats "Memory updated"), and the merge dedupes by record id.
        var records = cachedReviews()
        records.append(record)
        // Keep this small, device-local resilience cache. Hermes remains the
        // source of truth for normal messages; this only preserves summaries
        // that are emitted exclusively as stream events.
        records = Array(records.suffix(200))
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: reviewSummaryCacheKey)
        }
    }

    private func cachedReviews() -> [ReviewSummaryRecord] {
        guard let data = defaults.data(forKey: reviewSummaryCacheKey) else { return [] }
        return (try? JSONDecoder().decode([ReviewSummaryRecord].self, from: data)) ?? []
    }

    /// The most local notes kept, and the most text they hold together:
    /// a /background answer can run long.
    static let maximumRememberedLocalNotes = 200
    static let maximumRememberedLocalNoteBytes = 256 * 1024

    /// Saves one of the chat's own notes for it (see `mergeLocalNotes`).
    /// Device-local, like the review cache: Hermes never stores the notes.
    func persistLocalNote(_ record: LocalChatNoteRecord) {
        var records = cachedLocalNotes()
        // A notice Hermes updates in place keeps one record per dashboard;
        // another dashboard's notice under the same chat id and key stays
        // (issue 4299).
        records.removeAll {
            $0.id == record.id && $0.sessionId == record.sessionId && localNoteBelongsToDashboard($0, dashboardID: record.dashboardID)
                && $0.profile == record.profile && $0.matchesNoticeOwner(record.noticeBot)
        }
        records.append(record)
        records = Self.trimmedLocalNotes(records)
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: localChatNoteCacheKey)
        }
    }

    /// Removes one of the chat's own notes from the chat on screen and from
    /// the device, so no rebuild puts it back (issue 3696). Only a note
    /// Conduit drew (`slash-`); Hermes' rows, questions and approvals stay.
    /// The saved copy of every chat that held it is rewritten too, not only
    /// the chat on screen; a clear of one dashboard never touches another
    /// dashboard's record or the far chat it shows (issue 4299).
    func removeLocalNote(id: String, dashboardID: UUID? = nil, mutatesShownChat: Bool = true,
                         bot: String? = nil, everyChat: Bool = false, selected: [LocalChatNoteRecord]? = nil) {
        guard id.hasPrefix("slash-") else { return }
        // An interactive Remove is the chat on screen's; a clear passes the
        // dashboard it came through and whether the shown chat is that one.
        let scope = dashboardID ?? chatOnScreenDashboardID ?? activeDashboardID
        let owner = dashboardID == nil && id.hasPrefix("slash-notice-")
            ? activeSessionId.flatMap { ChatResumeStore.rpcProfileName(botChatCopyOwner(openAs: $0)) } : bot
        let own = activeSessionId.map { chatOwnSessionIDs(for: $0) } ?? []
        let matchedRecords = selected ?? localNotes(where: {
            $0.id == id && localNoteBelongsToDashboard($0, dashboardID: scope)
                && (!id.hasPrefix("slash-notice-") || savedRecordBelongs(sessionId: $0.sessionId, toOwnIDs: own))
                && (everyChat || ($0.profile == activeProfile && $0.matchesNoticeOwner(owner)))
        })
        if mutatesShownChat, messages.contains(where: { $0.id == id }) {
            messages.removeAll { $0.id == id }
            cacheMessagePresentation()
            // The saved copies the chat opens on next follow while connected,
            // so a launch or an offline open doesn't show the note again.
            recordOfflineChatCopy()
            keepBotChatCopy()
        }
        for record in matchedRecords {
            var resolved = record
            if resolved.dashboardID == nil {
                resolved.dashboardID = scope
                let registered = scope == activeDashboardID ? botChatCopyOwner(openAs: record.sessionId) : nil
                resolved.noticeBot = resolved.noticeBot ?? (everyChat ? ChatResumeStore.rpcProfileName(registered) : owner)
            }
            rewriteSavedChatCopy(removing: [id], for: resolved)
        }
        removeStoredLocalNotes(matchedRecords)
    }

    /// Whether a saved local note belongs to `dashboardID`: notices saved
    /// since issue 4299 carry their dashboard; nil (older notices, command
    /// notes) matches any scope, and a nil scope (tests, no saved dashboard)
    /// matches all.
    func localNoteBelongsToDashboard(_ record: LocalChatNoteRecord, dashboardID: UUID?) -> Bool {
        guard let dashboardID else { return true }
        return record.dashboardID == nil || record.dashboardID == dashboardID
    }

    /// Display IDs alone are not record keys: session and notice key may
    /// both contain hyphens. Delete only the records selected by the caller.
    func removeStoredLocalNotes(_ selected: [LocalChatNoteRecord]) {
        guard !selected.isEmpty else { return }
        var records = cachedLocalNotes()
        let count = records.count
        records.removeAll { selected.contains($0) }
        guard records.count != count else { return }
        if records.isEmpty {
            defaults.removeObject(forKey: localChatNoteCacheKey)
        } else if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: localChatNoteCacheKey)
        }
    }

    /// Rewrites the saved copy a removed note lived in — a profile's saved
    /// transcript and, when it is a Bot Chat's, its bot copy too — so an
    /// offline open doesn't draw it again (issue 4299).
    private func rewriteSavedChatCopy(removing ids: Set<String>, for record: LocalChatNoteRecord) {
        guard let dashboardID = record.dashboardID ?? activeDashboardID else { return }
        let profile = record.noticeBot ?? record.profile
        let durable = confirmedDurableSessionID(forRuntime: record.sessionId, profile: profile) ?? record.sessionId
        var identities = Self.ownSessionIDs(for: [record.sessionId, durable], in: sessions + cronSessions)
        identities.formUnion(conversationIdentityIndex.runtimeIDs(forDurable: durable, profile: profile))
        guard !identities.isEmpty else { return }
        removeRowsFromSavedCopies(
            ids: ids,
            identities: identities,
            dashboardID: dashboardID,
            profile: record.profile, bot: record.noticeBot
        )
    }

    /// Rewrites a profile's saved transcript and the Bot Chat copy, when the
    /// chat has one, without `ids` (issue 4299).
    func removeRowsFromSavedCopies(
        ids: Set<String>,
        replacement: ChatMessage? = nil,
        identities: Set<String>,
        dashboardID: UUID,
        profile: String,
        bot: String?
    ) {
        guard !ids.isEmpty, !identities.isEmpty else { return }
        // An in-flight reply can publish another copy after this clear.
        for chat in backgroundChats where chat.dashboardID == dashboardID && chat.profile == profile
            && chat.botChatCopyOwner?.bot == bot && !chat.sessionIDs.isDisjoint(with: identities) {
            if let replacement, let index = chat.state.messages.firstIndex(where: { ids.contains($0.id) }),
               !chat.state.messages.contains(where: { $0.id == replacement.id }) {
                chat.state.messages[index] = replacement
            }
            chat.state.messages.removeAll { ids.contains($0.id) }
        }
        let cached = replacement.flatMap(OfflineCachedMessage.init)
        offlineChatCache.removeRows(ids: ids, replacement: cached, identities: identities,
                                    dashboardID: dashboardID, profile: profile, bot: bot)
        guard let bot else { return }
        let key = Self.keptBotChatCopyKey(dashboardID: dashboardID, bot: bot)
        if let kept = keptBotChatCopies[key], let transcript = kept.transcript.removingRows(ids, replacement: cached) {
            keptBotChatCopies[key] = KeptBotChatCopy(sessionIDs: kept.sessionIDs, transcript: transcript)
        }
    }

    /// The newest notes within both limits; the newest one always stays.
    static func trimmedLocalNotes(_ records: [LocalChatNoteRecord]) -> [LocalChatNoteRecord] {
        var kept = Array(records.suffix(maximumRememberedLocalNotes))
        // A notice's detail counts too (issue 4222).
        func size(_ note: LocalChatNoteRecord) -> Int { note.content.utf8.count + (note.detail?.utf8.count ?? 0) }
        var bytes = kept.reduce(0) { $0 + size($1) }
        while bytes > maximumRememberedLocalNoteBytes, kept.count > 1 {
            bytes -= size(kept.removeFirst())
        }
        return kept
    }

    /// The saved notes that `matches` takes.
    func localNotes(where matches: (LocalChatNoteRecord) -> Bool) -> [LocalChatNoteRecord] {
        cachedLocalNotes().filter(matches)
    }

    private func cachedLocalNotes() -> [LocalChatNoteRecord] {
        guard let data = defaults.data(forKey: localChatNoteCacheKey) else { return [] }
        return (try? JSONDecoder().decode([LocalChatNoteRecord].self, from: data)) ?? []
    }

    func deviceConditionsChanged(_ conditions: DeviceConditions) {
        let wasUsable = networkPathUsable
        if networkPathUsable != conditions.pathSatisfied { networkPathUsable = conditions.pathSatisfied }
        guard conditions.pathGeneration != lastPathGeneration else { return }
        lastPathGeneration = conditions.pathGeneration
        networkPathChanged(satisfied: conditions.pathSatisfied, cameBack: !wasUsable)
    }

    /// Path reports on a churny network (handovers, a VPN reasserting) come
    /// often; only one every this long restarts the backoff.
    static let pathReconnectInterval: TimeInterval = 30

    /// The network path changed. A usable one checks the open socket at
    /// once. A reconnect waiting out its backoff (or the network) runs now,
    /// from the first step, when the network came back or the last such
    /// restart is 30 s old: the drop was most likely the old path.
    func networkPathChanged(satisfied: Bool, cameBack: Bool = false, now: Date = Date()) {
        guard satisfied else { return }
        client?.networkPathChanged()
        guard connection != nil, !isConnected, !isConnecting, reconnectTask != nil,
              canRunTransportRecovery else { return }
        if !cameBack, let lastPathReconnectAt,
           now.timeIntervalSince(lastPathReconnectAt) < Self.pathReconnectInterval { return }
        lastPathReconnectAt = now
        let purpose = recoverySequence.takeQueuedReconnectPurpose() ?? .preserveCurrent
        reconnectTask?()
        reconnectTask = nil
        reconnectAttempts = 0
        noteConnectionStep("Network changed")
        // Immediate: the delay doesn't depend on the path state read below.
        scheduleReconnect(immediately: true, purpose: purpose)
    }

    func restoreActiveSessionState(for profile: String) {
        clearPendingDecisionRestorationGuard()
        // A launch that opens a new chat brings none back (issue 5004).
        guard !chatResumeCoordinator.opensNewChat else {
            adoptSessionReference(nil, for: profile)
            activeSessionTitle = AppLocalization.string("New conversation")
            return
        }
        // A switch to Pulse's profile doesn't open Pulse's hidden chat either.
        if let home = pulseHomeChat, showsPulseScreen {
            forgetResumedPulseChat(home, profile: profile, among: sessions)
        }
        // The stored reference's KIND decides how its conversation restores.
        // Positive bot evidence reclassifies a legacy id-only reference (every
        // install upgrading from a build that could not record the kind), so a
        // Bot Chat written there before this build is not adopted as an
        // ordinary conversation of the workspace; with no evidence the
        // reference keeps its recorded kind and restores exactly as before.
        let reference = chatResumeCoordinator.lastSession(for: profile).map { stored in
            chatResumeCoordinator.reclassifySession(
                stored,
                for: profile,
                ownership: botOwnership
            )
        }
        adoptSessionReference(reference, for: profile)
    }

    // MARK: - Composer drafts kept between runs (issue 4311)

    /// The drafts' store, kept in Application Support. Unit tests build many
    /// AppStates in one process, so theirs stay in memory: no test reads
    /// another's drafts.
    static func makeDefaultComposerDraftStore() -> ComposerDraftStore {
        #if DEBUG
        if NSClassFromString("XCTestCase") != nil { return ComposerDraftStore() }
        #endif
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return ComposerDraftStore(
            fileURL: base.appendingPathComponent("ComposerDrafts", isDirectory: true)
                .appendingPathComponent("drafts.json")
        )
    }

    // MARK: - Offline chat cache (#99)

    #if DEBUG
    private static let testOfflineChatCacheRoot: URL? = {
        guard NSClassFromString("XCTestCase") != nil else { return nil }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflineChatCache-tests", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        return root
    }()
    #endif

    static func makeDefaultOfflineChatCache() -> OfflineChatCacheStore {
        #if DEBUG
        // Unit tests construct many AppStates in one process without
        // injecting a store: each gets its own subdirectory (so no test can
        // read another's copy) under ONE per-process root, which is wiped the
        // first time it is used — nothing accumulates across runs.
        if let testRoot = testOfflineChatCacheRoot {
            return OfflineChatCacheStore(
                directory: testRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            )
        }
        #endif
        // Leaving a chat, a reply settling or the list changing saves on the
        // store's own queue, never on the tap.
        return OfflineChatCacheStore(directory: OfflineChatCacheStore.defaultDirectory(), writesAsynchronously: true)
    }

    /// Saves the newest page of the conversation on screen. Only
    /// authoritative, connected state is recorded — never the offline copy
    /// itself, and never a transcript mid-reconciliation.
    func recordOfflineChatCopy() {
        guard isConnected,
              offlineChatPresentation == nil,
              turnState != .synchronizing,
              !messages.isEmpty,
              let dashboardID = activeDashboardID,
              let identities = offlineChatIdentities(),
              // A Bot Chat keeps no copy in a profile's saved chats, even when
              // a stray row of it is in the workspace's list
              // (`keepBotChatCopy` keeps its own).
              botStoreProfile(forSessionIDs: Array(identities)) == nil else { return }
        // The saved list is kept beside the live one while its older pages
        // load: a chat not in the live one yet goes by the id on screen, not
        // by the row that lists it.
        let listsEveryChat = savedChatListForActiveScope == nil
        if let workstream = openWorkstreamSession {
            // Hidden from the Chats list, so no row names its copy: the id
            // the plugin lists it under does, which its next open asks for
            // (`presentSavedWorkstreamWhileOpening`). Never the chat a
            // launch with nothing to resume shows.
            offlineChatCache.record(
                dashboardID: dashboardID,
                profile: activeProfile,
                sessionID: workstream.id,
                identities: workstream.ownIDs,
                title: workstream.title,
                messages: messages,
                sessions: sessions,
                listsEveryChat: listsEveryChat,
                becomesLastOpened: false
            )
            return
        }
        offlineChatCache.record(
            dashboardID: dashboardID,
            profile: activeProfile,
            sessionID: offlineChatDurableSessionID(identities: identities),
            activeID: listsEveryChat ? offlineChatActiveID : ChatScrollIdentityNormalization.sessionID(activeSessionId),
            identities: identities,
            title: activeSessionTitle,
            messages: messages,
            sessions: sessions,
            listsEveryChat: listsEveryChat
        )
    }

    /// The open chat's id as a workstream, when it is one, every id it has
    /// as its own, and its task's title. By those ids alone: the scroll
    /// identity can still hold the ids of the chat it was opened from.
    private var openWorkstreamSession: (id: String, ownIDs: Set<String>, title: String)? {
        guard let activeSessionId else { return nil }
        let ownIDs = chatOwnSessionIDs(for: activeSessionId).union([activeSessionId])
        guard let id = ownIDs.filter(isWorkstreamSession).min() else { return nil }
        return (id, ownIDs, botWork.workstream(forSession: [id])?.item.shownTitle ?? activeSessionTitle)
    }

    /// The key a saved transcript is stored under: the durable id of the
    /// catalog row this conversation matches (by runtime id, stored id, or
    /// alias) — the same `storedSessionId ?? id` that keys the saved session
    /// list — so a server that reports distinct runtime and stored ids still
    /// lines the transcript up with its sidebar row.
    /// Nil when the live catalog has no row for this conversation: the store
    /// then resolves the key from its saved session list, or skips the write.
    private func offlineChatDurableSessionID(identities: Set<String>) -> String? {
        let row = SavedRowIdentity.row(
            of: offlineChatActiveID,
            identities: identities,
            in: sessions,
            ownIDs: { [$0.id, $0.storedSessionId].compactMap { $0 } },
            aliases: \.alternateIds
        )
        return row.map { $0.storedSessionId ?? $0.id }
    }

    /// The id the on-screen conversation goes by: the one on screen when a
    /// row has it as its own, since the scroll identity takes the first row
    /// that has or lists it (issue 5285).
    private var offlineChatActiveID: String? {
        let open = ChatScrollIdentityNormalization.sessionID(activeSessionId)
        if let open, sessions.contains(where: { $0.id == open || $0.storedSessionId == open }) { return open }
        return ChatScrollIdentityNormalization.sessionID(activeChatScrollSessionIdentity.canonicalSessionID) ?? open
    }

    /// Every identity the on-screen conversation is known under.
    func offlineChatIdentities() -> Set<String>? {
        guard let active = offlineChatActiveID else { return nil }
        var identities = acceptedIdentitySessionIDs(forRequested: active)
        identities.formUnion(activeChatScrollSessionIdentity.equivalentSessionIDs)
        return identities
    }

    /// Cold launch: present the saved copy for the active dashboard until the
    /// server answers, and the Chats list as it was last shown until the
    /// live one lands. A no-op once any real transcript is on screen.
    func presentOfflineChatIfAvailable(dashboardID: UUID) {
        presentSavedChatListIfAvailable(dashboardID: dashboardID)
        // A notification tapped to launch Conduit shows its chat over the
        // one the launch shows, now that the saved list can name it.
        defer {
            let notifications = PushNotificationService.shared
            if let target = notifications.pendingTarget, !notifications.pendingRouteAwaitsCall {
                showNotificationChatWhileItOpens(target)
            }
        }
        // A message an earlier run, or an earlier visit here, left waiting
        // comes back as a draft, once the chat it goes to shows.
        defer { restorePendingSendsLeftBehind(dashboardID: dashboardID) }
        // The dashboard's Bot Chat copies, for the Bot Chats opened from here.
        defer { readKeptBotChatCopies(dashboardID: dashboardID) }
        // The other combined dashboards' bots, for Bots Home's first frame.
        defer { seedOtherCombinedDashboardsBotsFromKept() }
        guard offlineChatPresentation == nil, messages.isEmpty else { return }
        let snapshot = offlineChatCache.load(dashboardID: dashboardID, profile: activeProfile)
        // A launch resuming a Bot Chat shows its bot's copy, never the
        // workspace's chat.
        if let botCopy = launchBotChatCopy(dashboardID: dashboardID) {
            offlineChatPresentation = OfflineChatPresentation(
                dashboardID: dashboardID,
                profile: activeProfile,
                snapshot: snapshot ?? OfflineChatSnapshot(lastSessionID: nil, sessions: [], transcripts: []),
                displayedTranscript: botCopy
            )
            return
        }
        guard let snapshot,
              !snapshot.transcripts.isEmpty || !snapshot.sessions.isEmpty else { return }
        // A Bot Chat with no copy of its own shows none, with the saved list
        // still standing in: never a workspace transcript that happens to
        // share its id.
        let resumesBotChat = activeSessionId.map { botConversationProfile(for: $0) != nil } ?? false
        // Nor does a launch that opens a new chat show the last one.
        let displayed = resumesBotChat || chatResumeCoordinator.opensNewChat ? nil : Self.launchTranscriptID(in: snapshot, resuming: activeSessionId)
        offlineChatPresentation = OfflineChatPresentation(
            dashboardID: dashboardID,
            profile: activeProfile,
            snapshot: snapshot,
            displayedTranscript: displayed.flatMap {
                offlineChatCache.loadTranscript($0, dashboardID: dashboardID, profile: activeProfile)
            }
        )
    }

    /// The saved copy a launch shows: the conversation it resumes, by its id
    /// or a saved row's alias, never another one. A Bot Chat keeps no copy
    /// here (its own is `launchBotChatCopy`), so resuming one finds none,
    /// not the workspace's last chat. With nothing to resume, the chat saved
    /// last, of the ones the saved list has: a workstream's copy has no row
    /// there, and is never a launch's own pick.
    static func launchTranscriptID(in snapshot: OfflineChatSnapshot, resuming sessionID: String?) -> String? {
        guard let sessionID = ChatScrollIdentityNormalization.sessionID(sessionID) else {
            return snapshot.lastSessionID.flatMap { snapshot.transcript(for: $0) != nil ? $0 : nil }
                ?? snapshot.transcripts.first { copy in snapshot.sessions.contains { $0.id == copy.sessionID } }?.sessionID
        }
        if snapshot.transcript(for: sessionID) != nil { return sessionID }
        // A saved row owning the id without its rows shows none; an alias
        // stands in only for one row, as a profile switch's restore reads
        // it (`presentRestoredChatAfterProfileChange`).
        if snapshot.sessions.contains(where: { $0.id == sessionID }) { return nil }
        let aliasRows = snapshot.sessions.filter { $0.aliases.contains(sessionID) }
        guard aliasRows.count == 1, let row = aliasRows.first, snapshot.transcript(for: row.id) != nil else { return nil }
        return row.id
    }

    /// Header title: the saved conversation's title while the offline copy
    /// is on screen (a picked chat's row title), otherwise the live
    /// conversation's.
    var displayedChatTitle: String {
        if showsPendingNewChat { return AppLocalization.string("New conversation") }
        let title = offlineChatPresentation?.picked?.title
            ?? offlineChatPresentation?.displayedTranscript?.title
            ?? activeSessionTitle
        // A workstream's chat isn't in the list here (Hermes hides an open
        // one, and this app leaves a resolved one out), so it has no title
        // here: it takes its task's.
        if title == AppLocalization.string("New conversation"), let workstream = activeWorkstream {
            return workstream.item.shownTitle
        }
        return title
    }

    func dismissOfflineChatPresentation() {
        guard offlineChatPresentation != nil else { return }
        offlineChatPresentation = nil
    }
}
