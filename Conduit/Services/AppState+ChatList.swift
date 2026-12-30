//
//  AppState+ChatList.swift
//  Conduit
//
//  Moved out of AppState.swift (issue 828): Saved chat list; Stars (#757);
//  Read state (#454).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Saved chat list

    /// Lists the scope's saved Chats list while its live list hasn't landed:
    /// the same rows, icons, nests and project pages the list showed last
    /// time. A no-op once this scope's live list is in.
    func presentSavedChatListIfAvailable(dashboardID: UUID) {
        let profile = activeProfile
        guard dashboardID == activeDashboardID,
              savedChatListForActiveScope == nil,
              sessions.isEmpty, cronSessions.isEmpty,
              !liveChatListLanded(dashboardID: dashboardID, profile: profile),
              let saved = offlineChatCache.loadChatList(dashboardID: dashboardID, profile: profile),
              !saved.sessions.isEmpty || !saved.cronSessions.isEmpty else { return }
        let list = saved.relabeled()
        savedChatList = SavedChatListPresentation(dashboardID: dashboardID, profile: profile, list: list)
        // The rows' call and job icons and nests until the host's tags
        // answer, which merge over these.
        let tagKey = voiceHistoryKey(profile: profile)
        if voiceSessionTagsByKey[tagKey] == nil, !list.voiceTags.isEmpty {
            voiceSessionTagsByKey[tagKey] = list.voiceTags
        }
        // Project chats stay on their project pages until the tree loads.
        if list.supportsProjects, projects.isEmpty, !supportsProjects {
            projects = list.projects
            supportsProjects = true
            projectsSeededFromSavedList = true
        }
        noteConnectionStep("Saved chat list, \(list.sessions.count + list.cronSessions.count) rows")
    }

    /// Saves the Chats list as it shows now, for the next launch or switch
    /// to this profile. Only a list Hermes sent since the saved files were
    /// last wiped is saved, and only while signed in: a list still in memory
    /// from before a sign-in failure may be another account's. A row kept
    /// from the last saved list while the older chats load is saved again
    /// only when the phone's own pins name it: saved on the list's word, or
    /// on the flag Hermes sent when that list was read, a chat gone from
    /// Hermes would stay pinned in it (issues 5286, 5305).
    func recordSavedChatList() {
        guard connection != nil, !showLogin,
              let dashboardID = activeDashboardID,
              savableChatListScope == WidgetWorkspaceID(dashboardID: dashboardID, profile: activeProfile),
              !isShowingSavedChatList else { return }
        let live = Set(activeProfileSessions.map(\.id))
        let list = SavedChatList.capture(
            sessions: listedSessions.filter { live.contains($0.id) || isInThePhonesPins($0) },
            cronSessions: activeProfileCronSessions,
            isPinned: isPinnedWithoutTheSavedList,
            voiceTags: voiceSessionTagsByKey[voiceHistoryKey(profile: activeProfile)] ?? [:],
            projects: projects,
            supportsProjects: supportsProjects
        )
        offlineChatCache.recordChatList(list, dashboardID: dashboardID, profile: activeProfile)
    }

    /// This scope's live list just landed and replaces the saved one. A
    /// newest page alone keeps the saved pinned rows it lacks until the rest
    /// loads, so an older pinned chat doesn't blink out meanwhile.
    func savedChatListReplacedByLiveList(newestPageOnly: Bool, dashboardID: UUID?) {
        ResponsivenessSignposts.signposter.emitEvent("Live Chats list")
        // Every commit of the live list comes through here (a list read and
        // a chat sync alike): the rows are current again (issue 2706).
        chatListPredatesBackground = false
        savableChatListScope = dashboardID.map { WidgetWorkspaceID(dashboardID: $0, profile: activeProfile) }
        if let dashboardID { prefetchSavedChats(dashboardID: dashboardID) }
        // Done marks the agent set come with its turn's list read.
        refreshChatDoneMarks(profiles: [activeProfile])
        refreshChatMutes(profiles: [activeProfile])
        guard savedChatList != nil else { return }
        guard newestPageOnly, let saved = savedChatListForActiveScope else {
            savedChatList = nil
            return
        }
        // Pinned on the phone, or in the saved list: after a dashboard switch
        // the phone's pins start over from the newest page's alone.
        savedChatList = saved.keepingPinnedRows(
            missingFrom: activeProfileSessions,
            isPinned: { self.isSessionPinned($0) || saved.showedAsPinned($0) }
        )
    }

    /// The saved copies of this profile's chats opened last that the store
    /// reads ahead once the live list is in, and the profiles it reads
    /// ahead for a switch (each one's saved list and the chat it opens on).
    static let prefetchedSavedCopies = 6

    static let prefetchedSwitchProfiles = 8

    /// Reads ahead, off the main thread, what a tap shows next, so it comes
    /// from memory: the copies of this profile's chats opened last and its
    /// screens' kept answers, and for a profile switch, each other profile's
    /// saved list and last chat. The store does it once per profile until
    /// something is removed.
    private func prefetchSavedChats(dashboardID: UUID) {
        offlineChatCache.prefetch(
            dashboardID: dashboardID,
            profile: activeProfile,
            transcripts: Self.prefetchedSavedCopies,
            answers: true
        )
        // The answers about the whole Hermes (the Bots list's).
        offlineChatCache.prefetch(dashboardID: dashboardID, profile: KeptRoute.everyProfile, transcripts: 0, answers: true)
        for profile in profiles.filter({ $0 != activeProfile }).prefix(Self.prefetchedSwitchProfiles) {
            offlineChatCache.prefetch(dashboardID: dashboardID, profile: profile, transcripts: 1)
        }
    }

    func dismissSavedChatList() {
        chatPickedFromSavedList = nil
        // Project pages the saved list brought leave with it, unless Hermes'
        // own have replaced them.
        if projectsSeededFromSavedList {
            projects = []
            supportsProjects = false
        }
        guard savedChatList != nil else { return }
        savedChatList = nil
    }

    /// A row the saved list put there: every row while it shows, then the
    /// kept pinned ones. It takes no actions, which would act on a list
    /// Hermes hasn't sent yet.
    func isSavedChatRow(_ session: SessionSummary) -> Bool {
        // Another profile's row in All comes from Hermes' own listing.
        guard !isOtherProfileRow(session), session.combinedDashboardID == nil,
              let saved = savedChatListForActiveScope else { return false }
        return saved.isShowingSavedRows || saved.isKeptRow(session)
    }

    /// A saved row while the saved list still shows: Hermes hasn't sent a
    /// list for this scope yet, so a pin change on it waits (issue 4189). A
    /// kept pinned row, shown once the newest page is in, doesn't wait: it
    /// is this dashboard's own chat, and the live bridge is its (issue 4194).
    func waitsForLiveChatList(_ session: SessionSummary) -> Bool {
        isSavedChatRow(session) && savedChatListForActiveScope?.isShowingSavedRows == true
    }

    /// A tap on a Chats row. While the list is still the saved one, the chat
    /// shows at once (its saved copy, or its title while it opens) and opens
    /// for real once the live list lands.
    func openListedSession(_ session: SessionSummary) {
        // Another combined dashboard's row opens in place on its runtime
        // (or through a switch to it when it isn't kept connected).
        if let dashboardID = combinedChatDashboard(session) {
            openCombinedChat(session, in: dashboardID)
            return
        }
        // Another profile's row in All opens the way a link to it does:
        // the switch to its profile, then the chat.
        let owner = rowProfile(session)
        if owner != activeProfile {
            // A switch ends a call (but a live call that goes on across it): say so here, where the tap was.
            guard !isCallEndingProfileSwitch else {
                showSessionMutationNotice(AppLocalization.string("End the call to open a chat in another profile."))
                // Nothing opens: the chat the list closed over shows again now.
                releaseChatListHold()
                return
            }
            Task { @MainActor [weak self] in await self?.routeLinkedSession(session.id, toProfile: owner, listedRow: session) }
            return
        }
        guard isShowingSavedChatList, let dashboardID = activeDashboardID else {
            // A kept row isn't in the live list yet: it opens by its saved
            // durable id, as a pick does.
            requestOpenSession(isSavedChatRow(session) ? session.storedSessionId ?? session.id : session.id)
            return
        }
        // A newer destination than a New Chat or widget action on its way.
        widgetLaunchCoordinator.supersede()
        let profile = activeProfile
        let ids = Set(session.nestingIDs)
        let durableID = session.storedSessionId ?? session.id
        chatPickedFromSavedList = SavedChatListPick(
            dashboardID: dashboardID,
            profile: profile,
            sessionIDs: ids,
            openID: durableID,
            rowID: session.id
        )
        let snapshot = offlineChatPresentation.flatMap { $0.dashboardID == dashboardID && $0.profile == profile ? $0.snapshot : nil }
            ?? offlineChatCache.load(dashboardID: dashboardID, profile: profile)
            ?? OfflineChatSnapshot(lastSessionID: nil, sessions: [], transcripts: [])
        let saved = snapshot.transcripts.first { ids.contains($0.sessionID) }
        offlineChatPresentation = OfflineChatPresentation(
            dashboardID: dashboardID,
            profile: profile,
            snapshot: snapshot,
            displayedTranscript: saved.flatMap {
                offlineChatCache.loadTranscript($0.sessionID, dashboardID: dashboardID, profile: profile)
            },
            picked: OfflineChatPresentation.PickedChat(title: session.title, sessionIDs: ids, durableSessionID: durableID)
        )
    }

    /// Reads a listed chat's saved copy into memory off the main thread as
    /// its row shows, so tapping it shows the copy from memory rather than
    /// reading its file first (issue 1725).
    func warmSavedCopy(of session: SessionSummary) {
        // Another combined dashboard's copy isn't this one's to warm.
        guard let dashboardID = activeDashboardID, session.combinedDashboardID == nil else { return }
        // Another profile's row in All opens in its own profile: its copy is
        // kept under that one.
        // Its stored id first, where a copy is most often saved, then every
        // other id the row answers to, as the open looks it up.
        let ids = [session.storedSessionId].compactMap { $0 } + session.nestingIDs
        offlineChatCache.warmTranscript(ids, dashboardID: dashboardID, profile: rowProfile(session))
    }

    /// A chat opened while connected shows its saved copy until its own
    /// transcript lands, as a chat picked in the saved list does, so going
    /// back to a chat never shows it blank first (#1352). A chat with no
    /// copy opens as before, and so does one already picked in the saved
    /// list (its copy is up).
    ///
    /// A copy in memory shows at once. One that isn't is read off the main
    /// thread while the open goes ahead (issue 1826), and shows when it's
    /// in if this open (`transition`, `reconcileToken`) still owns the chat
    /// and Hermes' rows haven't come first.
    func presentSavedCopyWhileOpening(
        _ session: SessionSummary,
        openedAs sessionID: String,
        transition: UInt64,
        reconcileToken: UUID
    ) {
        presentSavedCopyWhileOpening(
            of: session.storedSessionId ?? session.id,
            answeringTo: Set(session.nestingIDs),
            title: session.title,
            openedAs: sessionID,
            transition: transition,
            reconcileToken: reconcileToken
        )
    }

    /// The same for a bot's workstream, whose chat is hidden from the Chats
    /// list and so has no row to go by: its stored id, as the plugin lists
    /// it, names its copy.
    func presentSavedWorkstreamWhileOpening(_ sessionID: String, transition: UInt64, reconcileToken: UUID) {
        presentSavedCopyWhileOpening(
            of: sessionID,
            answeringTo: [sessionID],
            title: botWork.workstream(forSession: [sessionID])?.item.shownTitle,
            openedAs: sessionID,
            transition: transition,
            reconcileToken: reconcileToken
        )
    }

    /// `title`: nil goes by the copy's own.
    private func presentSavedCopyWhileOpening(
        of durableID: String,
        answeringTo rowIDs: Set<String>,
        title: String?,
        openedAs sessionID: String,
        transition: UInt64,
        reconcileToken: UUID
    ) {
        guard let dashboardID = activeDashboardID else { return }
        let ids = rowIDs.union([sessionID])
        // A Bot Chat's row can turn up in the workspace's list (a stray from
        // older server data): its copy is the one kept in memory, never a file.
        guard botStoreProfile(forSessionIDs: Array(ids)) == nil else { return }
        if let picked = offlineChatPresentation?.picked, !picked.sessionIDs.isDisjoint(with: ids) { return }
        let profile = activeProfile
        offlineChatCache.readTranscript(durableID, dashboardID: dashboardID, profile: profile) { [weak self] saved in
            guard let self, let saved else { return }
            let applyIfCurrent: () -> Void = {
                guard self.chatViewportTransitionIsCurrent(generation: transition),
                      self.shownChat.reconciliationToken == reconcileToken,
                      self.reconciliation?.token == reconcileToken,
                      self.activeSessionId == sessionID,
                      self.activeDashboardID == dashboardID,
                      self.activeProfile == profile,
                      self.messages.isEmpty else { return }
                // Hermes' newest page of this chat came before the copy was
                // read. Another chat's rows still up give way to it.
                if let shown = self.offlineChatPresentation, shown.isHistoryPage,
                   !shown.chatSessionIDs.isDisjoint(with: ids) { return }
                self.offlineChatPresentation = OfflineChatPresentation(
                    dashboardID: dashboardID,
                    profile: profile,
                    snapshot: OfflineChatSnapshot(lastSessionID: nil, sessions: [], transcripts: []),
                    displayedTranscript: saved,
                    picked: OfflineChatPresentation.PickedChat(title: title ?? saved.title, sessionIDs: ids, durableSessionID: durableID)
                )
                ResponsivenessSignposts.signposter.emitEvent("Saved rows shown")
            }
            if case .unreachable = self.chatRuntimeRoute,
               let farChat = self.farChat,
               farChat.dashboardID == dashboardID,
               farChat.profile == profile {
                let standIn = DashboardRuntime()
                standIn.activeProfile = farChat.profile
                RuntimeScope.$runtime.withValue(standIn) {
                    RuntimeScope.$dashboardID.withValue(farChat.dashboardID) {
                        applyIfCurrent()
                    }
                }
                return
            }
            self.onChatRuntimeNow(applyIfCurrent)
        }
    }

    /// How long a history page waits for the resume it was asked beside
    /// before it shows on its own: one about to answer brings the chat
    /// itself, and nothing is drawn twice.
    static let historyPageGrace: Duration = .milliseconds(100)

    /// A chat opened with nothing to show draws the newest page of its
    /// history as soon as it's in, as a saved copy is drawn, while Hermes
    /// still resumes it: the resume can take seconds longer (the session
    /// read, its tools listed), and the page has the rows. The transcript
    /// built from both answers replaces it in place. A chat with rows or a
    /// copy up keeps them.
    func presentHistoryPageWhileOpening(
        _ page: PersistedSessionTranscript,
        of sessionID: String,
        reconcileToken: UUID,
        client openingClient: HermesClient,
        resume: ResumeAnswer
    ) {
        guard !resume.hasAnswered,
              messages.isEmpty,
              offlineChatPresentation?.displayedTranscript == nil,
              let dashboardID = activeDashboardID,
              transcriptMatchesSession(page, requestedSessionId: sessionID, resumedSessionId: sessionID) else { return }
        let profile = activeProfile
        // In the runtime this open runs in: a task keeps the scope it starts in.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.historyPageGrace)
            guard let self,
                  !resume.hasAnswered,
                  self.client === openingClient,
                  self.shownChat.reconciliationToken == reconcileToken,
                  self.reconciliation?.token == reconcileToken,
                  self.activeSessionId == sessionID,
                  self.activeDashboardID == dashboardID,
                  self.activeProfile == profile,
                  self.messages.isEmpty,
                  self.offlineChatPresentation?.displayedTranscript == nil else { return }
            let rows = OfflineChatCacheStore.keptRows(of: page.messages)
            guard !rows.isEmpty else { return }
            let row = (self.sessions + self.cronSessions).first { $0.nestingIDs.contains(sessionID) }
            // A Bot Chat goes by the id it opens as, as its kept copy does.
            let isBotChat = self.botConversationProfile(for: sessionID) != nil
            let durableID = isBotChat ? sessionID : row.map { $0.storedSessionId ?? $0.id } ?? sessionID
            let title = self.displayedChatTitle
            // One already up without rows (a launch's, a tapped
            // notification's) keeps what it is, and gets them.
            let shown = self.offlineChatPresentation
            let picked = OfflineChatPresentation.PickedChat(
                title: title,
                sessionIDs: Set(row?.nestingIDs ?? []).union([sessionID]),
                durableSessionID: durableID
            )
            var presentation = OfflineChatPresentation(
                dashboardID: dashboardID,
                profile: profile,
                snapshot: shown?.snapshot ?? OfflineChatSnapshot(lastSessionID: nil, sessions: [], transcripts: []),
                displayedTranscript: OfflineCachedTranscript(sessionID: durableID, title: title, savedAt: Date(), messages: rows),
                picked: shown == nil ? picked : shown?.picked
            )
            presentation.isHistoryPage = true
            self.offlineChatPresentation = presentation
            ResponsivenessSignposts.signposter.emitEvent("History page shown")
            self.landAtOwedReplyStart(reconcileToken: reconcileToken)
        }
    }

    /// An unread chat lands at its latest reply's start once, on the first
    /// of Hermes' rows to show: its history page's, or the transcript's.
    func landAtOwedReplyStart(reconcileToken: UUID) {
        guard shownChat.replyStartLandingOwed == reconcileToken else { return }
        shownChat.replyStartLandingOwed = nil
        chatReplyStartLandingRequest &+= 1
    }

    /// The chat a profile switched to opens on: the outgoing profile's
    /// transcript and any reply still streaming into it leave with it (it
    /// showed under the new chat's title for the whole switch, #1442). Its saved copy shows while Hermes sends it,
    /// or nothing does. A chat opened in that profile (All chats, a
    /// notification, a link) replaces it with its own as it opens.
    func presentRestoredChatAfterProfileChange() {
        messages = []
        clearStreamingText()
        resetReasoningTurn()
        dismissOfflineChatPresentation()
        guard let sessionID = activeSessionId else { return }
        // A chat a switch left mid-reply: its rows and the reply so far.
        if presentFollowedChatAfterProfileChange(sessionID) { return }
        if let bot = botConversationProfile(for: sessionID) {
            presentKeptBotChatCopy(bot: bot, openedAs: sessionID, title: activeSessionTitle)
            return
        }
        // Copies are saved under the chat's stored id, and the restored
        // reference can hold its runtime id: the saved list's row maps one
        // to the other. A row that owns the id wins over one that only
        // borrows it, and an alias two rows borrow maps to neither.
        let rows = savedChatListForActiveScope?.list.sessions ?? []
        let aliasRows = rows.filter { $0.nestingIDs.contains(sessionID) }
        let row = rows.first { $0.id == sessionID || $0.storedSessionId == sessionID }
            ?? (aliasRows.count == 1 ? aliasRows.first : nil)
        let durableID = row.map { $0.storedSessionId ?? $0.id } ?? sessionID
        guard let dashboardID = activeDashboardID else { return }
        let profile = activeProfile
        let sessionIDs = Set([sessionID] + (row?.nestingIDs ?? []))
        // Off the main thread when it isn't in memory (issue 1826): it shows
        // if the switch still opens on this chat with nothing else up yet.
        offlineChatCache.readTranscript(durableID, dashboardID: dashboardID, profile: profile) { [weak self] saved in
            guard let self, let saved,
                  self.activeSessionId == sessionID,
                  self.activeDashboardID == dashboardID,
                  self.activeProfile == profile,
                  self.messages.isEmpty,
                  self.offlineChatPresentation == nil else { return }
            self.offlineChatPresentation = OfflineChatPresentation(
                dashboardID: dashboardID,
                profile: profile,
                snapshot: OfflineChatSnapshot(lastSessionID: nil, sessions: [], transcripts: []),
                displayedTranscript: saved,
                picked: OfflineChatPresentation.PickedChat(
                    title: self.activeSessionTitle,
                    sessionIDs: sessionIDs,
                    durableSessionID: durableID
                )
            )
        }
    }

    /// A Bot Chat has no row of its own, so it keeps no copy in a profile's
    /// saved chats: the one on screen is kept when it's left, by dashboard
    /// and bot, to show while it opens again (#1352), in memory and in a
    /// file of its own (`SavedBotChatCopy`), read back after a relaunch.
    struct KeptBotChatCopy {
        let sessionIDs: Set<String>
        let transcript: OfflineCachedTranscript
    }

    static func keptBotChatCopyKey(dashboardID: UUID, bot: String) -> String {
        "\(dashboardID.uuidString)|\(bot)"
    }

    /// A chat left after Load earlier brought in rows older than Hermes'
    /// newest page: its loaded rows and paging window, kept in memory so
    /// opening it again grafts Hermes' newest page onto them, as a reconnect
    /// does, instead of starting again from one page (issue 1825). Only such
    /// chats are kept: any other one's rows are its saved copy and the page
    /// the open reads anyway.
    struct LeftBackfilledTranscript {
        /// Nil for a connection with no saved dashboard.
        let dashboardID: UUID?
        let sessionIDs: Set<String>
        let messages: [ChatMessage]
        let window: PersistedTranscriptWindowState
    }

    static let maxLeftBackfilledTranscripts = 3

    /// How many rows a chat holds before it lets go of the oldest pages
    /// Load earlier brought in: twice the saved copy's 500 (issue 1828).
    static let loadedHistoryRowLimit = 1_000

    /// The reader is back at the newest row: a chat past the limit lets go
    /// of its oldest loaded pages, out of sight above them, and Load earlier
    /// brings them back from Hermes (Eric, 2026-11-05, issue 1828). Only
    /// between turns and on Hermes' own rows.
    func trimLoadedHistoryIfLong() {
        guard turnState == .idle,
              !chatReaderIsUpInOlderRows,
              offlineChatPresentation == nil,
              reconciliation == nil,
              let window = persistedTranscriptWindow,
              persistedTranscriptWindowOwnershipIsCurrent(window),
              let trimmed = PersistedTranscriptWindow.trimmingLoadedHistory(
                messages, window: window, keeping: Self.loadedHistoryRowLimit
              ) else { return }
        messages = trimmed.messages
        persistedTranscriptWindow = trimmed.window
    }

    /// Keeps the chat on screen as it's left, when Load earlier brought in
    /// its older rows: Hermes' rows only, never saved rows standing in.
    func keepLeftBackfilledTranscript() {
        guard offlineChatPresentation == nil,
              turnState != .synchronizing,
              !messages.isEmpty,
              let window = persistedTranscriptWindow, window.hasBackfilledPrefix else { return }
        let dashboardID = activeDashboardID
        // The ids its window's own open vouched for together, never the
        // scroll identity's aliases, which can name the chat it replaced.
        let sessionIDs = window.trustedSessionIDs
        leftBackfilledTranscripts.removeAll {
            $0.dashboardID == dashboardID && !$0.sessionIDs.isDisjoint(with: sessionIDs)
        }
        // A long chat lets go of its oldest pages as it's left between
        // turns from its newest row (issue 1828). A reader up in the older
        // rows keeps them, so their place there comes back with the chat.
        // A Load earlier still in flight is dropped by the open.
        var leftWindow = window
        leftWindow.isLoadingEarlier = false
        let trimmed = turnState == .idle && !chatReaderIsUpInOlderRows
            ? PersistedTranscriptWindow.trimmingLoadedHistory(
                messages, window: leftWindow, keeping: Self.loadedHistoryRowLimit
            )
            : nil
        let kept = trimmed ?? (messages: messages, window: leftWindow)
        guard kept.window.hasBackfilledPrefix else { return }
        leftBackfilledTranscripts.append(LeftBackfilledTranscript(
            dashboardID: dashboardID,
            sessionIDs: sessionIDs,
            messages: kept.messages,
            window: kept.window
        ))
        if leftBackfilledTranscripts.count > Self.maxLeftBackfilledTranscripts {
            leftBackfilledTranscripts.removeFirst(leftBackfilledTranscripts.count - Self.maxLeftBackfilledTranscripts)
        }
    }

    /// An open that never landed (cancelled, or overtaken by a newer one)
    /// puts back the kept rows it took, for the next open.
    func putBackLeftBackfilledTranscript(_ kept: LeftBackfilledTranscript) {
        guard !leftBackfilledTranscripts.contains(where: {
            $0.dashboardID == kept.dashboardID && !$0.sessionIDs.isDisjoint(with: kept.sessionIDs)
        }) else { return }
        leftBackfilledTranscripts.append(kept)
        if leftBackfilledTranscripts.count > Self.maxLeftBackfilledTranscripts {
            leftBackfilledTranscripts.removeFirst(leftBackfilledTranscripts.count - Self.maxLeftBackfilledTranscripts)
        }
    }

    /// The kept chat a reconcile into an empty chat is (an open, the chat a
    /// profile switch opens on), taken from memory: the transcript it builds
    /// is the chat's from here, kept again when it's left. The reconcile
    /// grafts onto it only when its window owns the conversation Hermes
    /// resumed and Hermes' page overlaps its rows, as a reconnect's graft
    /// does; otherwise Hermes' page stands alone.
    func takeLeftBackfilledTranscript(for sessionIDs: Set<String>, profile: String) -> LeftBackfilledTranscript? {
        let dashboardID = activeDashboardID
        guard let index = leftBackfilledTranscripts.lastIndex(where: {
                  $0.dashboardID == dashboardID
                      && profilesMatch($0.window.profile, profile)
                      && !$0.sessionIDs.isDisjoint(with: sessionIDs)
              }) else { return nil }
        return leftBackfilledTranscripts.remove(at: index)
    }

    /// Kept chats go with their saved copies: a deleted chat, a removed
    /// dashboard, a sign-out, Delete saved chats. So does a chat followed
    /// while its reply runs, or the reply's end would save it again.
    func forgetLeftBackfilledTranscripts(dashboardID: UUID?, sessionIDs: Set<String>? = nil) {
        leftBackfilledTranscripts.removeAll { kept in
            (dashboardID == nil || kept.dashboardID == dashboardID)
                && sessionIDs.map { !kept.sessionIDs.isDisjoint(with: $0) } != false
        }
        stopFollowingChats(dashboardID: dashboardID, sessionIDs: sessionIDs)
    }

    /// Keeps the Bot Chat on screen, as `recordOfflineChatCopy` saves any
    /// other chat: connected, authoritative rows only.
    func keepBotChatCopy() {
        guard isConnected,
              offlineChatPresentation == nil,
              turnState != .synchronizing,
              let dashboardID = activeDashboardID,
              let sessionID = activeSessionId,
              let identities = offlineChatIdentities(),
              // The bot owning the id the chat is open as: the registry names
              // the bot each open was for. Never one the chat's other ids name:
              // the scroll identity's aliases can still name the chat it
              // replaced, another bot's, or a Bot Chat an ordinary chat
              // replaced (#1352).
              let bot = ChatResumeStore.rpcProfileName(botChatCopyOwner(openAs: sessionID)) else { return }
        keepBotChatCopy(
            of: messages,
            bot: bot,
            dashboardID: dashboardID,
            sessionIDs: identities.union([sessionID]),
            openAs: sessionID,
            title: activeSessionTitle
        )
    }

    /// Keeps `rows` as `bot`'s Bot Chat copy on `dashboardID`: the chat on
    /// screen as it's left, or a followed Bot Chat whose reply finished
    /// after it was left (`saveBackgroundChatCopy`).
    func keepBotChatCopy(
        of messages: [ChatMessage],
        bot: String,
        dashboardID: UUID,
        sessionIDs: Set<String>,
        openAs sessionID: String,
        title: String
    ) {
        let rows = messages.compactMap(OfflineCachedMessage.init)
            .suffix(OfflineChatCacheStore.maxMessagesPerTranscript)
        guard !rows.isEmpty else { return }
        let key = Self.keptBotChatCopyKey(dashboardID: dashboardID, bot: bot)
        // Up to 500 rows each, so the copies kept in memory are bounded by
        // count too: the least recently kept goes (#1831).
        if let oldest = Self.keptBotChatCopyToDrop(keptAt: keptBotChatCopies.mapValues(\.transcript.savedAt), adding: key) {
            keptBotChatCopies[oldest] = nil
        }
        let kept = KeptBotChatCopy(
            sessionIDs: sessionIDs.union([sessionID]),
            transcript: OfflineCachedTranscript(
                sessionID: sessionID,
                title: title,
                savedAt: Date(),
                messages: Array(rows)
            )
        )
        keptBotChatCopies[key] = kept
        // And on the phone, under the dashboard and bot, never a profile's
        // saved chats: a launch back into it shows it too. Written on the
        // store's queue.
        offlineChatCache.recordBotChatCopy(
            SavedBotChatCopy(bot: bot, sessionIDs: kept.sessionIDs.sorted(), transcript: kept.transcript),
            dashboardID: dashboardID
        )
    }

    /// Reads the dashboard's Bot Chat copies on the phone into memory, once
    /// a run, off the main thread, for `presentKeptBotChatCopy`. A copy kept
    /// this run is newer and stays; the in-memory cap holds.
    func readKeptBotChatCopies(dashboardID: UUID) {
        guard botChatCopiesReadFromDisk.insert(dashboardID).inserted else { return }
        offlineChatCache.readBotChatCopies(dashboardID: dashboardID) { [weak self] copies in
            guard let self else { return }
            for copy in copies.sorted(by: { $0.transcript.savedAt > $1.transcript.savedAt }) {
                self.addKeptBotChatCopy(copy, dashboardID: dashboardID)
            }
        }
    }

    /// A copy read from the phone, unless one is kept for its bot already or
    /// memory holds as many as it keeps. Its rows go through the same
    /// presentation as one kept this run.
    /// `opening`: the copy of the chat opening now, which takes the place of
    /// the least recently kept one when memory is full.
    @discardableResult
    private func addKeptBotChatCopy(_ copy: SavedBotChatCopy, dashboardID: UUID, opening: Bool = false) -> KeptBotChatCopy? {
        let key = Self.keptBotChatCopyKey(dashboardID: dashboardID, bot: copy.bot)
        if let kept = keptBotChatCopies[key] { return kept }
        if opening, let oldest = Self.keptBotChatCopyToDrop(keptAt: keptBotChatCopies.mapValues(\.transcript.savedAt), adding: key) {
            keptBotChatCopies[oldest] = nil
        }
        guard keptBotChatCopies.count < Self.maxKeptBotChatCopies else { return nil }
        let kept = KeptBotChatCopy(sessionIDs: Set(copy.sessionIDs), transcript: copy.transcript)
        keptBotChatCopies[key] = kept
        return kept
    }

    /// A cold launch resuming a Bot Chat: its bot's copy, read on the
    /// caller so it shows from the first frame, when it was kept under the
    /// id being resumed. Never another bot's or the workspace's chat.
    func launchBotChatCopy(dashboardID: UUID) -> OfflineCachedTranscript? {
        guard let sessionID = activeSessionId,
              let bot = ChatResumeStore.rpcProfileName(botConversationProfile(for: sessionID)) else { return nil }
        let key = Self.keptBotChatCopyKey(dashboardID: dashboardID, bot: bot)
        let kept: KeptBotChatCopy
        if let inMemory = keptBotChatCopies[key] {
            kept = inMemory
        } else if let saved = offlineChatCache.loadBotChatCopy(dashboardID: dashboardID, bot: bot) {
            kept = addKeptBotChatCopy(saved, dashboardID: dashboardID, opening: true)
                ?? KeptBotChatCopy(sessionIDs: Set(saved.sessionIDs), transcript: saved.transcript)
        } else {
            return nil
        }
        guard kept.sessionIDs.contains(sessionID) else { return nil }
        // Under the id it opens as, as `presentKeptBotChatCopy` shows it.
        return OfflineCachedTranscript(
            sessionID: sessionID,
            title: kept.transcript.title,
            savedAt: kept.transcript.savedAt,
            messages: kept.transcript.messages
        )
    }

    /// A deleted bot's copy goes from memory and the phone, and its Bot
    /// Chat is no longer followed, so a reply finishing later keeps none.
    func forgetBotChatCopy(dashboardID: UUID, bot: String) {
        guard let bot = ChatResumeStore.rpcProfileName(bot) else { return }
        let followed = backgroundChats
            .filter { $0.dashboardID == dashboardID && $0.botChatCopyOwner?.bot == bot }
            .reduce(into: Set<String>()) { $0.formUnion($1.sessionIDs) }
        if !followed.isEmpty { stopFollowingChats(dashboardID: dashboardID, sessionIDs: followed) }
        keptBotChatCopies[Self.keptBotChatCopyKey(dashboardID: dashboardID, bot: bot)] = nil
        offlineChatCache.removeBotChatCopy(dashboardID: dashboardID, bot: bot)
    }

    /// The bot whose copy the chat open as `sessionID` is, as it was before
    /// any bot open since noted its destination over that id.
    func botChatCopyOwner(openAs sessionID: String) -> String? {
        if let outgoing = outgoingBotChatCopyOwner, outgoing.sessionID == sessionID {
            return outgoing.bot
        }
        return botConversationProfile(for: sessionID)
            ?? botStoreProfile(forSessionIDs: [sessionID])
    }

    /// Notes the ids a bot open is for, after taking the owner of the chat
    /// on screen: the open keeps that chat's copy when it flushes, and a
    /// destination sharing its id must not take it.
    func noteBotChatOpen(_ sessionIDs: [String?], bot: BotProfile) {
        if let active = activeSessionId, outgoingBotChatCopyOwner?.sessionID != active {
            outgoingBotChatCopyOwner = (active, botChatCopyOwner(openAs: active))
        }
        let normalized = sessionIDs.compactMap(ChatScrollIdentityNormalization.sessionID)
        // A compressed Bot Chat's reply push may name an older runtime/root
        // while the confirmed lookup opens the tip, with no catalog row to
        // supply the lineage root. Carry the confirmed ids into this tap's
        // landing set so the tip still opens at the reply (issue 4299).
        if isOpeningNotificationSession, !notificationReplyLandingIDs.isEmpty,
           !Set(normalized).isDisjoint(with: notificationReplyLandingIDs) {
            notificationReplyLandingIDs.formUnion(normalized)
        }
        // Far Bot Chat opens also use beginNotificationOpenAttempt. Leave
        // the enclosing far route’s seed intact for its defer to clear.
        for sessionID in sessionIDs {
            noteBotChatSession(sessionID, profile: bot.name, label: bot.displayLabel)
        }
    }

    /// The copy kept of `bot`'s Bot Chat on this dashboard. From the phone
    /// when memory doesn't hold it: memory was full with another
    /// dashboard's, or the read of this dashboard's copies was cut short by
    /// a removal.
    func keptBotChatCopy(of bot: String) -> KeptBotChatCopy? {
        guard let dashboardID = activeDashboardID, let bot = ChatResumeStore.rpcProfileName(bot) else { return nil }
        return keptBotChatCopies[Self.keptBotChatCopyKey(dashboardID: dashboardID, bot: bot)]
            ?? offlineChatCache.loadBotChatCopy(dashboardID: dashboardID, bot: bot)
                .flatMap { addKeptBotChatCopy($0, dashboardID: dashboardID, opening: true) }
    }

    /// `presentSavedCopyWhileOpening` for a Bot Chat: its kept copy, when
    /// the chat being opened is one of the ids it was kept under. It is what
    /// was on screen when the chat was left, a /new's compaction included.
    func presentKeptBotChatCopy(bot: String, openedAs sessionID: String, title: String?) {
        // Spelled as the registry spells the bot the copy was kept for.
        guard let dashboardID = activeDashboardID,
              let bot = ChatResumeStore.rpcProfileName(bot),
              let kept = keptBotChatCopy(of: bot),
              kept.sessionIDs.contains(sessionID) else { return }
        // Under the id it opens as, the Bot Chat's own: the one it was kept
        // under was that run's runtime id, and words typed while it opens
        // must keep to a draft the chat finds again.
        let transcript = OfflineCachedTranscript(
            sessionID: sessionID,
            title: kept.transcript.title,
            savedAt: kept.transcript.savedAt,
            messages: kept.transcript.messages
        )
        offlineChatPresentation = OfflineChatPresentation(
            dashboardID: dashboardID,
            profile: activeProfile,
            snapshot: OfflineChatSnapshot(lastSessionID: nil, sessions: [], transcripts: []),
            displayedTranscript: transcript,
            picked: OfflineChatPresentation.PickedChat(
                title: title ?? kept.transcript.title,
                sessionIDs: kept.sessionIDs.union([sessionID]),
                durableSessionID: sessionID
            )
        )
    }

    /// The chat picked in the saved list for this scope, as the id to open it
    /// by: its live row's when the live list has it, else its saved durable
    /// id. Forgotten once taken; a pick from another scope is dropped.
    func takeChatPickedFromSavedList(dashboardID: UUID?, profile: String) -> String? {
        guard let pick = chatPickedFromSavedList else { return nil }
        chatPickedFromSavedList = nil
        guard pick.dashboardID == dashboardID, pick.profile == profile else {
            if offlineChatPresentation?.isPickedChat == true { dismissOfflineChatPresentation() }
            return nil
        }
        let ids = pick.sessionIDs
        if let live = (activeProfileSessions + activeProfileCronSessions).first(where: { !ids.isDisjoint(with: $0.nestingIDs) }) {
            // The open goes by the live row's id, which may be new (a fresh
            // runtime id): its saved copy stays up for that open too.
            if offlineChatPresentation?.picked?.sessionIDs.isDisjoint(with: ids) == false {
                offlineChatPresentation?.picked?.sessionIDs.formUnion(live.nestingIDs)
            }
            return live.id
        }
        return pick.openID
    }

    /// Opens the chat picked in the saved list. An open that fails takes its
    /// copy down too, so a read-only chat doesn't stay up with nothing on
    /// its way, unless Hermes couldn't be reached: the reconnect brings it.
    func openChatPickedFromSavedList(_ sessionID: String) {
        requestOpenSession(sessionID) { [weak self] _ in
            // A restore that failed for now keeps the copy: its rows are
            // what the pill and its Retry sit over.
            guard let self, !self.openChatOpenFailureCanBeRetried,
                  let copy = self.offlineChatPresentation,
                  copy.isPickedChat, !copy.waitsForHermes else { return }
            self.dismissOfflineChatPresentation()
        }
    }

    /// The widget coordinator's pending link changed. A New Chat on its way
    /// shows as its chat, except during a call, which refuses it. A Talk on
    /// its way shows its call screen.
    func widgetLaunchPendingLinkChanged(_ link: WidgetLaunchLink?) {
        if link?.action == .talk {
            presentWaitingCallIfNeeded()
        } else {
            endWaitingCall(owner: .widget)
        }
        let pending = link?.action == .newChat && !isVoiceCallInProgress ? link?.workspace : nil
        guard pending != pendingNewChat else { return }
        pendingNewChat = pending
        // The new chat is the one on screen now, not a chat picked in the
        // saved list before it.
        guard pending != nil else { return }
        chatPickedFromSavedList = nil
        if offlineChatPresentation?.isPickedChat == true { dismissOfflineChatPresentation() }
    }

#if DEBUG
    var chatPickedFromSavedListIDForTesting: String? { chatPickedFromSavedList?.rowID }
#endif

    /// How often this dashboard's saved chats were wiped this run, alone or
    /// with every other's.
    func savedChatWipeCount(of dashboardID: UUID) -> Int {
        savedChatWipes &+ savedChatWipesByDashboard[dashboardID, default: 0]
    }

    func wipeOfflineChatCache(dashboardID: UUID?) {
        if let dashboardID {
            savedChatWipesByDashboard[dashboardID, default: 0] &+= 1
            offlineChatCache.removeDashboard(dashboardID)
            keptBotChatCopies = keptBotChatCopies.filter { !$0.key.hasPrefix("\(dashboardID.uuidString)|") }
        } else {
            savedChatWipes &+= 1
            offlineChatCache.removeAll()
            keptBotChatCopies.removeAll()
        }
        // Another combined dashboard's bots drawn from the copies just
        // removed go with them; ones read this run stay.
        dropKeptCopyCombinedDashboardBots(dashboardID: dashboardID)
        // So does the copy Studio's Room draws while its chat opens.
        forgetStudioRoomSavedCopy(dashboardID: dashboardID)
        // And the one the Work panel draws while its workstream opens.
        forgetWorkBesideSavedCopy(dashboardID: dashboardID)
        forgetLeftBackfilledTranscripts(dashboardID: dashboardID)
        // The ring's quota read for it goes too, with when it was asked: the
        // next sign-in may be another account, so its first ring reads anew.
        planLimits = planLimits.filter { dashboardID != nil && $0.key.dashboardID != dashboardID }
        narrowedReasoning = narrowedReasoning.filter { dashboardID != nil && $0.key.dashboardID != dashboardID }
        // Chat pictures kept on the phone go with the chats. Their files are
        // named by a hash, so they cannot be told apart by server.
        TranscriptImageCache.purge()
        TranscriptPictureMemory.forgetAll()
        HTMLPreviewDocuments.shared.removeAll(dashboardID: dashboardID)
        // And the Artifacts page's thumbnails of the host's files.
        ArtifactThumbnailCache.purge()
        // And the rows the Artifacts lists showed.
        ArtifactsShownFeeds.forgetAll()
        // So do that dashboard's pinned replies (#918): they keep reply
        // text, and the next sign-in may be another account. Every other
        // dashboard keeps its own.
        if let dashboardID { clearPinnedReplies(inDashboard: dashboardID) } else { clearPinnedReplies() }
        // So do its confirmations' answers still waiting to reach the host:
        // a Say instead keeps the user's words (issue 2041).
        presentedScreens.forgetAnswers(dashboardID: dashboardID)
        // So do the summaries describing its runs of steps.
        forgetStepSummaries(scopePrefix: dashboardID.map { "\(Self.dashboardPreferenceBucket($0))." })
        // Local slash/notice notes, review summaries, and predictions aren't
        // dashboard-scoped, so clear them only when wiping the active dashboard
        // (or all dashboards), never when signing out a non-active dashboard.
        if dashboardID == nil || dashboardID == activeDashboardID {
            defaults.removeObject(forKey: reviewSummaryCacheKey)
            defaults.removeObject(forKey: localChatNoteCacheKey)
            forgetPredictiveState()
        }
        leaveSavedChats(dashboardID: dashboardID)
    }

    /// What of the saved chats is in memory (the copy and list on screen,
    /// picture reads under way, whether the list may be saved) leaves with
    /// its dashboard, whether the dashboard's files are wiped or kept.
    func leaveSavedChats(dashboardID: UUID?, keepingWordsOnTheirWay: Bool = false) {
        shownChat.inlineImageRowsUnavailable.removeAll()
        shownChat.inlineImageRowFetches.values.forEach { $0.cancel() }
        shownChat.inlineImageRowFetches.removeAll()
        if offlineChatPresentation.map({ dashboardID == nil || $0.dashboardID == dashboardID }) == true {
            offlineChatPresentation = nil
        }
        if savedChatList.map({ dashboardID == nil || $0.dashboardID == dashboardID }) == true {
            dismissSavedChatList()
        }
        if savableChatListScope.map({ dashboardID == nil || $0.dashboardID == dashboardID }) == true {
            savableChatListScope = nil
        }
        // So does a message waiting for one of its chats: its file stays for
        // the next visit there unless the dashboard's saved chats are wiped.
        leaveComposerSends(dashboardID: dashboardID, keepingWordsOnTheirWay: keepingWordsOnTheirWay)
    }

    /// One of the chat's own notes Conduit drew (`slash-`), never a row of Hermes'.
    static func isLocalNote(_ message: ChatMessage) -> Bool {
        message.role == .system && message.id.hasPrefix("slash-")
    }

    /// Drops other combined dashboards' bots that were drawn from kept
    /// copies (one dashboard's, or every one's when `dashboardID` is nil);
    /// ones read this run stay.
    func dropKeptCopyCombinedDashboardBots(dashboardID: UUID?) {
        combinedDashboardBots = combinedDashboardBots.filter {
            (dashboardID != nil && $0.key != dashboardID) || !combinedDashboardBotsAreKeptCopy($0.key)
        }
    }

    /// Settings' Delete Saved Chats: every dashboard's saved Chats lists,
    /// conversation copies, kept pictures, the chats' command notes and the
    /// answers its screens last showed, on this phone. The chat in use and its picture reads carry
    /// on; the list is saved again once Hermes next sends it.
    func deleteSavedChats() {
        // Pending messages are the user's words, including those parked
        // on other dashboards. Keep their files rather than rewriting only
        // the messages currently loaded in memory.
        savedChatWipes &+= 1
        offlineChatCache.removeSavedChats()
        keptBotChatCopies.removeAll()
        // Other combined dashboards' bots drawn from the rosters just removed
        // go with them; ones read this run stay.
        dropKeptCopyCombinedDashboardBots(dashboardID: nil)
        // So does the copy Studio's Room draws while its chat opens.
        forgetStudioRoomSavedCopy(dashboardID: nil)
        // And the one the Work panel draws while its workstream opens.
        forgetWorkBesideSavedCopy(dashboardID: nil)
        // The ring's quota copied from them goes too; when each was asked
        // stays, so a read still on its way and the next one keep their
        // order and pace (a live read puts the quota back).
        planLimits = planLimits.mapValues { PlanLimitsRead(quotas: nil, askedAt: $0.askedAt) }
        // Chats followed after they were left stop being followed, so their
        // reply's end saves no copy, and none of their notes, again.
        forgetLeftBackfilledTranscripts(dashboardID: nil)
        TranscriptImageCache.purge()
        TranscriptPictureMemory.forgetAll()
        // The Artifacts page's thumbnails kept on the phone too.
        ArtifactThumbnailCache.purge()
        HTMLPreviewDocuments.shared.removeAll()
        // The summaries describing runs of steps go with the chats.
        forgetStepSummaries(scopePrefix: nil)
        // So do the chats' own notes (what commands printed), which Hermes
        // never stores (issue 3696), the chat on screen's included: left
        // there, leaving it would save them into its copies again.
        defaults.removeObject(forKey: localChatNoteCacheKey)
        if messages.contains(where: Self.isLocalNote) {
            messages.removeAll(where: Self.isLocalNote)
        }
        if connection == nil, let copy = offlineChatPresentation {
            // Until this launch's sign-in goes through, the copy is what keeps
            // the app and its Retry up: it stays, with nothing saved in it,
            // still the chat picked or waiting for Hermes (issue 5287).
            var emptied = OfflineChatPresentation(
                dashboardID: copy.dashboardID,
                profile: copy.profile,
                snapshot: OfflineChatSnapshot(lastSessionID: nil, sessions: [], transcripts: []),
                displayedTranscript: nil,
                picked: copy.picked
            )
            emptied.isBackgroundReply = copy.isBackgroundReply
            emptied.waitsForHermes = copy.waitsForHermes
            offlineChatPresentation = emptied
        } else {
            dismissOfflineChatPresentation()
        }
        dismissSavedChatList()
        savableChatListScope = nil
    }

    var offlineChatCacheForTesting: OfflineChatCacheStore { offlineChatCache }

    /// Assigns the active profile and fences deferred presentation-cache
    /// work: any coalesced flush scheduled under another profile becomes
    /// stale the moment the identity changes. Call this instead of assigning
    /// `activeProfile` directly so no mutation site can skip the fence.
    ///
    /// Deliberately NOT flushing here: on rollbacks (failed switches) the
    /// still-active identity does not own the restored in-memory content,
    /// so the synchronous outgoing-transcript flush belongs at each forward
    /// transition site (`switchProfile`, `connect(with:profile:)`) where
    /// that ownership is guaranteed. Both fence conditions in
    /// `schedulePresentationCacheFlush` are intentionally redundant — string
    /// equality is the readable guard, the wrapping `&+= 1` (overflows only
    /// after ~9.2×10^18 switches — unreachable) catches A→B→A round-trips —
    /// do not simplify either away.
    func setActiveProfile(_ newValue: String) {
        guard newValue != activeProfile else { return }
        // The pane's chat and each chat window's are the outgoing
        // profile's, whatever changed it: a switch closes them first, and
        // so does a profile Hermes no longer has, or one a sign-in brings.
        closeKeptChats()
        activeProfile = newValue
        // The Inbox rows belong to the outgoing profile's scope too: clear
        // them here, not only when the Inbox page's refresh next runs.
        shownRuntime.hermesInbox.enterScope(hermesInboxScopeKey, resetAvailability: false)
        // A chat error waiting behind a room was the outgoing profile's chat's.
        chatErrorBehindRoom = nil
        widgetSettledCatalogOwner = nil
        keepDelegateAgents(of: [])
        publishWidgetCurrentWorkspace(dashboardID: activeDashboardID, profile: newValue)
        // The Plan limits widget shows the profile in use's providers.
        Task { await saveUsageWidgetAccess() }
        // The Inbox widget's stores start from the profile in use.
        Task { await saveInboxWidgetAccess() }
        presentationCacheProfileEpoch &+= 1
        // The saved copy and list belong to the outgoing profile's scope.
        dismissOfflineChatPresentation()
        dismissSavedChatList()
        // So do the unsaved voice calls Voice settings counts.
        publishVoiceCallSaveStatus()
        // And the Watch voice checks: this profile's decide whether calls
        // ring the Watch. Rescoped here, not only by the refresh below, so
        // a Watch call before that refresh's first await can't read the
        // outgoing profile's checks.
        rescopeWatchCallVoices()
        Task { await refreshWatchCallVoices() }
    }

#if DEBUG
    /// Deterministic-test access to the pending coalesced flush. Awaiting its
    /// value settles every deferred-write decision (cancelled, fenced, or
    /// completed) without wall-clock timing. Test-only plumbing; compiled out
    /// of release builds.
    var presentationCacheFlushOperationForTesting: Task<Void, Never>? {
        presentationCacheFlushTask
    }

    func setActiveProfileForTesting(_ profile: String) {
        setActiveProfile(profile)
    }

    func setProjectsForTesting(_ projects: [ProjectSummary]) {
        self.projects = projects
    }
#endif

    // MARK: - Stars (#757)

    func isSessionStarred(_ session: SessionSummary) -> Bool {
        // Another combined dashboard's row: its own dashboard's stars.
        if let far = farMarksDashboard(session) { return isFarSessionStarred(session, in: far) }
        return sessionStars.isStarred(session, profile: rowProfile(session))
    }

    func toggleSessionStarred(_ session: SessionSummary) {
        if let far = farMarksDashboard(session) { return toggleFarSessionStarred(session, in: far) }
        let profile = rowProfile(session)
        guard sessionBelongsToProfile(session, profile: profile) else { return }
        setSessionStarred(session, starred: !isSessionStarred(session), profile: profile)
    }

    func setSessionStarred(_ session: SessionSummary, starred: Bool, profile: String,
                           now: Double = Date().timeIntervalSince1970 * 1000) {
        var stars = sessionStars
        stars.set(session, starred: starred, profile: profile, now: now)
        guard !stars.hasSameRecords(as: sessionStars) else { return }
        sessionStars = stars
        stars.save(to: defaults, scope: dashboardListsScope)
        scheduleSharedChatSync()
    }

    // MARK: - Read state (#454)

    func isSessionUnread(_ session: SessionSummary) -> Bool {
        isSessionUnread(session, holding: isTurnStillWriting(session))
    }

    /// Whether there is anything unseen at all, a running turn's held dot
    /// included: for a caller that would act on the chat being read.
    func hasUnseenActivity(_ session: SessionSummary) -> Bool {
        isSessionUnread(session, holding: false)
    }

    private func isSessionUnread(_ session: SessionSummary, holding: Bool) -> Bool {
        // Another combined dashboard's row: Hermes' flag there. This
        // dashboard's read state is its own chats', whatever id they share.
        if let far = farMarksDashboard(session) { return isFarSessionUnread(session, in: far) }
        return chatReadState.isUnread(session, profile: rowProfile(session),
                                      turnRunning: holding)
    }

    /// Where an unread chat's open lands: the first reply since it was last
    /// seen, by the times that say it's unread (issue 5670).
    func unreadReplyLanding(_ session: SessionSummary) -> ReplyStartLanding {
        let seenAt = farMarksDashboard(session) == nil
            ? chatReadState.lastSeen(session, profile: rowProfile(session))
            : session.readWatermark.flatMap { $0 > 0 ? $0 : nil }
        return seenAt.map { .firstUnread(since: $0 + ChatReadState.activityClockSlack) } ?? .latestReply
    }

    /// Whether the row's unread state waits for its turn to end, by the live
    /// registry or the host's last answer. A chat waiting on the user doesn't
    /// wait. Only where the host can leave a running turn's rows out: the
    /// profile in use on a plugin with `last-visible-running`.
    func isTurnStillWriting(_ session: SessionSummary) -> Bool {
        guard pluginHoldsRunningTurns, !isOtherProfileRow(session) else { return false }
        let status = sessionLiveStatus(session)
        guard status != .needsInput else { return false }
        return status == .working || chatReadState.isRunningAtHost(session, profile: activeProfile)
    }

    /// Whether a turn is running in the conversation or it waits on the user.
    /// The open chat's own running turn is authoritative for "working", so
    /// its row says what its working line says; the registry snapshot can
    /// lag it by a poll.
    func sessionLiveStatus(_ session: SessionSummary) -> SessionLiveStatus? {
        // Another combined dashboard's row: its own registry and waits,
        // read through its kept connection (AppState+FarLiveStatus).
        if let far = farMarksDashboard(session) { return farSessionLiveStatus(session, in: far) }
        // A snapshot from before a disconnect may be long stale.
        let registry = isConnected && liveSessionStatusProfile == activeProfile
            ? liveSessionStatusIndex.status(for: session)
            : nil
        // Another profile's row reads its own profile's registry, read by
        // name, since Hermes' session authority lists only the profile it's
        // asked for; until that read lands, the profile in use's, which on
        // the legacy dashboard lists every profile's (#1353). Never the open
        // chat, which is the profile in use's.
        guard !isOtherProfileRow(session) else { return otherProfileLiveStatus(session, fallback: registry) }
        if sessionMatchesActiveSession(session) {
            if registry == .needsInput { return .needsInput }
            // Running while the chat shows its working line, stale or not:
            // a Mac window that isn't frontmost goes inactive, which marks
            // the turn state stale while its events keep coming, and the
            // row had gone quiet beside a chat still saying it worked
            // (issue 1615).
            if isBusy { return .working }
            // A known idle is fresher than a poll; while the chat is still
            // syncing, or its idle is stale, the registry decides.
            let localIdleKnown = !turnStateIsStale && turnState == .idle
            return localIdleKnown ? nil : registry
        }
        return registry
    }

    /// Re-reads the live registry while the chat list is on screen. Cheap: an
    /// in-memory snapshot that resumes and changes nothing. Gateways without
    /// `session.active_list` just leave the filters empty. The rows also go
    /// through the identity index on purpose: each snapshot is the same
    /// authoritative evidence the foreground probe records, and re-recording
    /// an unchanged binding is a no-op.
    ///
    /// Returns false when the read failed (a gateway without the method
    /// counts as read: there is nothing to ask).
    @discardableResult
    func refreshLiveSessionStatuses() async -> Bool {
        guard sceneIsInView else { return false }
        // Its own task: a slow plugin read must not hold up live status.
        Task { [weak self] in await self?.refreshDesktopViewsIfDue() }
        Task { [weak self] in await self?.refreshLastVisibleIfNeeded() }
        Task { [weak self] in await self?.refreshLatestPreviewsIfNeeded() }
        // The other combined dashboards' rows, through their kept connections.
        Task { [weak self] in await self?.refreshFarLiveSessionStatusesIfDue() }
        guard let client, isConnected else { return false }
        guard client !== activeListUnsupportedClient else { return true }
        // The other profiles on screen are read at the same time, by name.
        let others = startOtherProfilesLiveStatusReads(client)
        let read = await readOwnLiveSessionStatuses(client)
        await finishOtherProfilesLiveStatusReads(others, client: client)
        return read
    }

    /// The profile in use's registry (no profile named: the client's own).
    private func readOwnLiveSessionStatuses(_ client: HermesClient) async -> Bool {
        let profile = activeProfile
        do {
            let rows: [LiveSessionStatus]
            if let probeActiveSessions = chatResumeLifecycleOperations.probeActiveSessions {
                rows = try await probeActiveSessions(client)
            } else {
                rows = try await client.activeSessions()
            }
            guard profile == activeProfile, self.client === client else { return true }
            // Assigned only on a change: every publish redraws the chat list.
            if !liveSessionStatusAvailable { liveSessionStatusAvailable = true }
            activeListFailureLoggedClient = nil
            recordActiveListEvidence(rows, profile: profile)
            latestActiveList = (rows, profile, ObjectIdentifier(client), chatSyncNow())
            return true
        } catch {
            // Stop asking a gateway that doesn't have the method; a new
            // connection probes again. Other failures retry on the next tick.
            if isMethodUnavailable(error) {
                activeListUnsupportedClient = client
                if self.client === client, liveSessionStatusAvailable { liveSessionStatusAvailable = false }
                return true
            } else if client !== activeListFailureLoggedClient {
                activeListFailureLoggedClient = client
                sessionCatalogLog.notice(
                    "Live status poll failed: \(LogRedaction.describing(error), privacy: .public)"
                )
            }
            return false
        }
    }

    static let desktopViewsInterval: TimeInterval = 15

    /// Reads which chats Hermes Desktop (or the web dashboard) had on the
    /// host (notifier plugin 0.12+), so reading a chat there reads it here.
    /// The chat Desktop has selected stays seen for as long as it stays
    /// selected there (Eric's call on #454). Hermes' own read flag stays
    /// untouched: writing it would put Desktop's unread dot on the chat it
    /// has open.
    func refreshDesktopViewsIfDue() async {
        guard isSceneActive, let bridge = dashboardTicketBridge else { return }
        // Keyed by host, not bridge: a sign-in or header change rebuilds the
        // bridge for the same host, whose record still holds.
        if bridge.baseURL != desktopViewsHost { resetDesktopViews(host: bridge.baseURL) }
        switch notifierPlugin.state {
        case .reported(_, let capabilities) where capabilities.contains("desktop-views"):
            break
        case .unknown:
            return
        case .reported, .predatesCapabilities:
            // The host answered without the route: its record goes too.
            if !chatReadState.desktopSeenThrough.isEmpty { resetDesktopViews(host: bridge.baseURL) }
            return
        }
        let profile = activeProfile
        let now = Date()
        if let last = desktopViewsFetchedAt[profile], now.timeIntervalSince(last) < Self.desktopViewsInterval { return }
        desktopViewsFetchedAt[profile] = now
        var path = "/api/plugins/conduit_push/sessions/desktop-views"
        if let cursor = desktopViewsCursor[profile] { path += "?since=\(cursor)" }
        let response: [String: Any]
        do {
            // The hook watching Desktop runs in the dashboard process (#1336).
            response = try await bridge.requestJSON(
                path: DashboardPath.withProfile(path, profile: profile, parameter: notifierPlugin.dashboardProfileParameter))
        } catch {
            // The next tick past the interval asks again; one line per host.
            if !desktopViewsFailureLogged {
                desktopViewsFailureLogged = true
                sessionCatalogLog.notice(
                    "Desktop views read failed: \(LogRedaction.describing(error), privacy: .public)"
                )
            }
            return
        }
        guard isSceneActive, bridge === dashboardTicketBridge, profile == activeProfile,
              let update = Self.desktopViewsUpdate(from: response, cursor: desktopViewsCursor[profile])
        else { return }
        desktopViewsFailureLogged = false
        desktopViewsCursor[profile] = update.cursor
        guard !update.seen.isEmpty else { return }
        updateChatReadState { $0.recordDesktopViews(update.seen, profile: profile) }
        observeChatReadState()
    }

    /// Asks the host when each chat that looks unread last got a row the
    /// chat shows (notifier plugin 0.214+), so a bot's background turn (a
    /// workstream's wake, a silence marker, tool rows, a compaction) doesn't
    /// mark its chat unread with nothing new to read (#3594). Only chats
    /// whose count moved since they were last asked about go out.
    /// The plugin answers which row each chat last showed (notifier 0.214+).
    var pluginAnswersLastVisible: Bool {
        guard case .reported(_, let capabilities) = notifierPlugin.state else { return false }
        return capabilities.contains("last-visible")
    }

    /// The plugin can leave a running turn's rows out of that answer.
    var pluginHoldsRunningTurns: Bool {
        guard case .reported(_, let capabilities) = notifierPlugin.state else { return false }
        return capabilities.contains("last-visible-running")
    }

    func refreshLastVisibleIfNeeded() async {
        guard isSceneActive, let bridge = dashboardTicketBridge else { return }
        guard pluginAnswersLastVisible else { return }
        let profile = activeProfile
        let now = Date()
        // At most once a desktop-views interval per profile, so a chat the
        // host can't answer for isn't asked about on every poll.
        if let last = lastVisibleAskedAt[profile], now.timeIntervalSince(last) < Self.desktopViewsInterval { return }
        let working = pluginHoldsRunningTurns
            ? Set(readStateSessions.filter { sessionLiveStatus($0) == .working }.map(ChatReadState.durableID(for:)))
            : []
        let asking = Array(chatReadState.needsLastVisible(readStateSessions, profile: profile, working: working)
            .prefix(Self.lastVisibleBatch))
        guard !asking.isEmpty else { return }
        lastVisibleAskedAt[profile] = now
        // Hermes stores a chat's rows under its stored id; a compressed
        // chat's new rows land in its newest segment, which the row names.
        var byStoredID: [String: LastVisibleAsk] = [:]
        for session in asking {
            guard let count = session.messageCount else { continue }
            byStoredID[session.storedSessionId ?? session.id] = LastVisibleAsk(
                durableID: ChatReadState.durableID(for: session), count: count, activity: session.lastActivityAt)
        }
        let asked = Set(byStoredID.values.map(\.durableID))
        let path = DashboardPath.withProfile(
            "/api/plugins/conduit_push/sessions/last-visible", profile: profile,
            parameter: notifierPlugin.dashboardProfileParameter)
        let response: [String: Any]
        do {
            response = try await bridge.requestJSON(
                path: path, method: "POST", body: ["ids": Array(byStoredID.keys), "hold_running": true])
        } catch {
            // The chats stay unread by their count, as before; the next poll asks again.
            if !lastVisibleFailureLogged {
                lastVisibleFailureLogged = true
                sessionCatalogLog.debug("Last visible read failed: \(LogRedaction.describing(error), privacy: .public)")
            }
            // Nor does an older answer keep holding a chat whose turn may be over.
            guard bridge === dashboardTicketBridge else { return }
            updateChatReadState { $0.forgetHostRunning(asked, profile: profile) }
            return
        }
        lastVisibleFailureLogged = false
        guard isSceneActive, bridge === dashboardTicketBridge, profile == activeProfile else { return }
        let values = Self.lastVisibleValues(from: response, asked: byStoredID) ?? [:]
        let running = Self.lastVisibleRunning(from: response, asked: byStoredID)
        updateChatReadState {
            if !values.isEmpty { $0.recordLastVisible(values, profile: profile, running: running) }
            $0.forgetHostRunning(asked.subtracting(values.keys).subtracting(running), profile: profile)
        }
        if !values.isEmpty { observeChatReadState() }
        scheduleHostRunningRecheck()
    }

    /// A chat the host said is running is asked about again on its own: the
    /// list's poll slows down and stops off screen, and that answer is what
    /// lights the dot of a turn that ended, and counts it on the app icon.
    private func scheduleHostRunningRecheck() {
        lastVisibleRecheck?.cancel()
        lastVisibleRecheck = nil
        let profile = activeProfile
        guard pluginHoldsRunningTurns,
              readStateSessions.contains(where: { chatReadState.isRunningAtHost($0, profile: profile) }) else { return }
        let wait = PollCadence.stretched(Self.desktopViewsInterval, by: deviceConditions())
        let runtime = shownRuntime
        lastVisibleRecheck = Task { [weak self, weak runtime] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled, self.shownRuntime === runtime else { return }
            self.lastVisibleRecheck = nil
            await self.refreshLastVisibleIfNeeded()
            // Not asked (the list's poll just did, or Conduit is off screen): try again.
            if self.lastVisibleRecheck == nil { self.scheduleHostRunningRecheck() }
        }
    }

    /// The most chats one last-visible read asks about (the plugin's cap).
    static let lastVisibleBatch = 200

    /// One chat a last-visible read asks about, as it was listed then.
    struct LastVisibleAsk {
        var durableID: String
        var count: Int
        var activity: TimeInterval?
    }

    /// Parses the plugin's `last-visible` reply into each asked chat's
    /// `LastVisible`, keyed by durable id, or nil when it isn't a successful read.
    nonisolated static func lastVisibleValues(
        from response: [String: Any],
        asked: [String: LastVisibleAsk]
    ) -> [String: ChatReadState.LastVisible]? {
        guard response["ok"] as? Bool == true, let sessions = response["sessions"] as? [String: Any] else { return nil }
        var values: [String: ChatReadState.LastVisible] = [:]
        for (storedID, value) in sessions {
            guard let chat = asked[storedID] else { continue }
            if value is NSNull {
                values[chat.durableID] = .init(count: chat.count, at: nil, activity: chat.activity)
            } else if let number = value as? NSNumber, number.doubleValue.isFinite {
                values[chat.durableID] = .init(count: chat.count, at: number.doubleValue, activity: chat.activity)
            }
        }
        return values
    }

    /// The chats the plugin's `last-visible` reply says still have a turn
    /// running, by durable id; none from a plugin that doesn't say.
    nonisolated static func lastVisibleRunning(
        from response: [String: Any],
        asked: [String: LastVisibleAsk]
    ) -> Set<String> {
        guard let running = response["running"] as? [String] else { return [] }
        return Set(running.compactMap { asked[$0]?.durableID })
    }

    func resetDesktopViews(host: String?) {
        desktopViewsHost = host
        desktopViewsFetchedAt = [:]
        desktopViewsCursor = [:]
        desktopViewsFailureLogged = false
        updateChatReadState { $0.forgetDesktopViews() }
    }

    /// Parses the plugin's `desktop-views` reply into each chat's
    /// `seen_through` time and the next `since` cursor, or nil when the reply
    /// isn't a successful read.
    nonisolated static func desktopViewsUpdate(
        from response: [String: Any],
        cursor: TimeInterval?
    ) -> (seen: [String: TimeInterval], cursor: TimeInterval)? {
        guard response["ok"] as? Bool == true, let views = response["views"] as? [String: Any] else { return nil }
        var seen: [String: TimeInterval] = [:]
        var next = cursor ?? 0
        for (id, value) in views {
            guard let entry = value as? [String: Any],
                  let time = (entry["seen_through"] as? NSNumber)?.doubleValue, time.isFinite else { continue }
            seen[id] = time
            // A chat still selected reports the moment of this read; only
            // settled times move the "newer than" cursor.
            if entry["open"] as? Bool != true { next = max(next, time) }
        }
        return (seen, next)
    }

    func markSessionRead(_ session: SessionSummary) {
        if let far = farMarksDashboard(session) { return setFarSessionsUnread([session], in: far, unread: false) }
        let profile = rowProfile(session)
        // Hermes' watermark too, so other devices see it read (issue 3492).
        let share = chatReadState.readNeedsSharing(session, profile: profile)
        updateChatReadState { $0.markSeen(session, profile: profile) }
        if share {
            writeSessionUnreadFlag(session, unread: false, profile: profile)
        }
    }

    func markSessionUnread(_ session: SessionSummary) {
        if let far = farMarksDashboard(session) { return setFarSessionsUnread([session], in: far, unread: true) }
        let profile = rowProfile(session)
        updateChatReadState { $0.markUnread(session, profile: profile) }
        writeSessionUnreadFlag(session, unread: true, profile: profile)
    }

    func markAllSessionsRead() {
        // What All lists: the chats and pinned cron runs (#485), and in the
        // All profiles view the other profiles' chats too.
        let others = isAllProfilesChatsOn ? chatListSessions.filter(isOtherProfileRow) : []
        // And the other combined dashboards' chats it lists beside them:
        // the rows the Chats list shows, none under an id it already holds
        // (V2ChatsView's `listed`).
        let shown = pulseHomeChat == nil ? chatListSessions : chatListSessions.filter { !isPulseHomeChat($0) }
        let far = chatListCombinedChats(excluding: Set(shown.map(\.id)))
        markSessionsRead(activeProfileSessions + activeProfileCronSessions.filter { isSessionPinned($0) } + others + far)
    }

    /// Marks a whole nest read at once (#556 follow-up): a parent row's
    /// "Mark as read" clears the aggregate dot it shows — its own unread
    /// and every descendant's.
    func markSessionNestRead(_ sessions: [SessionSummary]) {
        markSessionsRead(sessions)
    }

    /// One mark-seen ledger update for the batch (each session whose read
    /// goes to Hermes records its own generation), then one request at a time
    /// through the dashboard bridge.
    private func markSessionsRead(_ sessions: [SessionSummary]) {
        // Another combined dashboard's rows: each on its own dashboard.
        // One that isn't connected keeps its flags, with no notice here.
        let farUnread = sessions.filter { farMarksDashboard($0) != nil && !$0.isArchived && isSessionUnread($0) }
        for (dashboardID, rows) in Dictionary(grouping: farUnread, by: { farMarksDashboard($0) }) {
            if let dashboardID, keptDashboardRuntimes[dashboardID] != nil {
                setFarSessionsUnread(rows, in: dashboardID, unread: false)
            }
        }
        let sessions = sessions.filter { farMarksDashboard($0) == nil }
        // Each row under its own profile: All lists several.
        // Hermes' flag too: a row only hidden here still owes Hermes its read.
        let unread = sessions.filter { !$0.isArchived && (isSessionUnread($0) || $0.isUnread == true) }
            .map { (session: $0, profile: rowProfile($0)) }
        guard !unread.isEmpty else { return }
        let flagged = unread.filter { chatReadState.readNeedsSharing($0.session, profile: $0.profile) }
        updateChatReadState { state in
            for row in unread { state.markSeen(row.session, profile: row.profile) }
        }
        let writes = flagged.compactMap { preparedUnreadFlagWrite($0.session, unread: false, profile: $0.profile) }
        guard !writes.isEmpty else { return }
        Task {
            for write in writes { await write() }
        }
    }

    /// Applies a change and persists the ledger when it moved, under the key
    /// of the runtime in scope's dashboard (`chatReadLedgerKeyInScope`).
    /// Publishes only on a real change: listings arrive often and most
    /// change nothing here.
    func updateChatReadState(_ change: (inout ChatReadState) -> Void) {
        var next = chatReadState
        change(&next)
        guard next != chatReadState else { return }
        let ledgerChanged = next.ledger != chatReadState.ledger
        chatReadState = next
        if ledgerChanged, let data = try? JSONEncoder().encode(next.ledger),
           let key = chatReadLedgerKeyInScope {
            defaults.set(data, forKey: key)
        }
        // Another dashboard's read state (a far room or Bot Chat read in
        // place) isn't one the badge watches (issue 4349).
        if ledgerChanged, shownRuntime !== runtimeOnScreen { scheduleAppIconBadgeRefresh() }
    }

    /// Where the ledger in scope is saved: its dashboard's own key. The
    /// screen's is the dashboard its read state was loaded for, not the one
    /// the registry selects meanwhile; a kept runtime's is its dashboard's
    /// (issue 3768). Nil for a runtime that is no dashboard's (a far chat's
    /// stand-in, or a kept one let go while a scope still holds it): what's
    /// read into it is no dashboard's record, so it saves nothing.
    var chatReadLedgerKeyInScope: String? {
        let runtime = shownRuntime
        let kept = keptDashboardRuntimes.contains { $0.value.runtime === runtime }
        guard runtime === runtimeOnScreen || kept else { return nil }
        let dashboardID = runtime === runtimeOnScreen
            ? chatReadStateDashboardID : dashboardID(of: runtime)
        return Self.chatReadLedgerKey(scope: Self.dashboardPreferenceBucket(dashboardID))
    }

    /// The ledger saved for a dashboard. One a build before issue 3768 kept
    /// for the whole app is the first dashboard to read one's (at launch,
    /// the selected one), as the stars are: it moves there once. With no
    /// dashboard to own it (a launch that couldn't read the saved ones yet,
    /// or a server outside them) it is read where it lies and left for the
    /// dashboard adopted after.
    func storedChatReadLedger(dashboardID: UUID?) -> ChatReadLedger {
        let key = Self.chatReadLedgerKey(scope: Self.dashboardPreferenceBucket(dashboardID))
        if let data = defaults.data(forKey: key) {
            return (try? JSONDecoder().decode(ChatReadLedger.self, from: data)) ?? ChatReadLedger()
        }
        guard let data = defaults.data(forKey: Self.legacyChatReadLedgerKey),
              let legacy = try? JSONDecoder().decode(ChatReadLedger.self, from: data)
        else { return ChatReadLedger() }
        if dashboardID != nil {
            defaults.set(data, forKey: key)
            defaults.removeObject(forKey: Self.legacyChatReadLedgerKey)
        }
        return legacy
    }

    /// The screen's read state is the dashboard selected's saved one (issue
    /// 3768): at launch and on every switch, as its stars are. Only where its
    /// ledger differs from the one saved, so what isn't saved (a read flag's
    /// write still out) stays while the dashboard doesn't change. A call in
    /// another dashboard's scope loads nothing: the dashboard it names isn't
    /// the one on screen. Nor while a switch still clears the outgoing
    /// dashboard's rows (`readStateWaitsForOutgoingRows`): observed against
    /// the target's ledger, a cron row of its left a moment would be read
    /// into it.
    func loadChatReadState(dashboardID: UUID?) {
        guard actingOnRuntimeOnScreen, !readStateWaitsForOutgoingRows else { return }
        chatReadStateDashboardID = dashboardID
        let stored = storedChatReadLedger(dashboardID: dashboardID)
        guard runtimeOnScreen.chatReadState.ledger != stored else { return }
        runtimeOnScreen.chatReadState = ChatReadState(ledger: stored)
    }

    /// Takes up a kept dashboard's read state as the screen's, a flag write
    /// still on its way included, so a read made through its far row
    /// outranks its last list until its Hermes takes the flag. A dashboard
    /// signed in quietly shows no kept lists for `showKeptLists` to carry
    /// it (issue 3767).
    func adoptKeptChatReadState(_ state: ChatReadState, dashboardID: UUID?) {
        guard actingOnRuntimeOnScreen, !readStateWaitsForOutgoingRows,
              chatReadStateDashboardID == dashboardID,
              runtimeOnScreen.chatReadState != state else { return }
        runtimeOnScreen.chatReadState = state
    }

    /// The rows the chat list shows with read state: the chats plus cron
    /// runs, which the Cron filter lists (#485).
    var readStateSessions: [SessionSummary] {
        activeProfileSessions + activeProfileCronSessions
    }

    func observeChatReadState() {
        let profile = activeProfile
        // The same rows every read-state query sees.
        let listed = readStateSessions
        var seenThrough = Set<String>()
        let followsRewinds = pluginAnswersLastVisible
        let turnsOpen = pluginHoldsRunningTurns
            ? Set(listed.filter { sessionLiveStatus($0) != nil || chatReadState.isRunningAtHost($0, profile: profile) }
                .map(ChatReadState.durableID(for:)))
            : nil
        let now = chatReadStateNow()
        updateChatReadState {
            seenThrough = $0.observe(listed, profile: profile, followsRewinds: followsRewinds, turnsOpen: turnsOpen, now: now)
        }
        clearHermesFlagsSeenHere(listed.filter { seenThrough.contains(ChatReadState.durableID(for: $0)) }, profile: profile)
        noteActiveChatSeen(respectingMarks: true)
    }

    /// Rows whose latest activity the user saw in the chat before leaving
    /// it: Hermes flags them unread (the activity postdates the watermark
    /// written when the chat opened), so the flag is cleared, as reading the
    /// chat to the end would have. A mark (Mark as Unread, here or on
    /// Desktop) stays.
    private func clearHermesFlagsSeenHere(_ rows: [SessionSummary], profile: String) {
        for session in rows where !session.isArchived
            && chatReadState.serverUnread(session, profile: profile)
            && !chatReadState.isExplicitlyUnread(session, profile: profile)
            && chatReadState.mayRewritePassively(session, profile: profile) {
            writeSessionUnreadFlag(session, unread: false, profile: profile)
        }
    }

    /// The open chat counts as seen while it is actually on screen: the app is
    /// in front and the sessions drawer isn't covering it. Seeing it also
    /// clears Hermes' flag when activity set it. Opening a chat reads it
    /// outright. Anything else (a listing refresh, closing the drawer,
    /// returning to the app) leaves a chat the user, or Desktop, explicitly
    /// marked unread alone, the way Desktop keeps a marked chat unread until
    /// you open it again.
    /// Not while a Bot Chat on its way covers it (`botChatCoversOpenChat`),
    /// whoever asks: a catalog refresh meanwhile reads nothing into it.
    func noteActiveChatSeen(respectingMarks: Bool = false) {
        // The list closed over it for another chat's open: until that chat
        // shows, or this one shows again (a plain close of the list, a tap
        // on it), a reply it got under the list hasn't shown (issue 4390).
        guard isSceneActive, !showSidebar, !botChatCoversOpenChat, !chatListHoldsChatOnScreen else { return }
        // It shows again: leaving it counts from here on (noteChatLeft).
        chatLeftForList = nil
        if let session = readStateSessions.first(where: sessionMatchesActiveSession) {
            let profile = activeProfile
            if respectingMarks {
                if chatReadState.isExplicitlyUnread(session, profile: profile) { return }
                // Catch-up never re-sends a write Hermes hasn't confirmed yet.
                if !chatReadState.mayRewritePassively(session, profile: profile) {
                    updateChatReadState { state in
                        state.markSeen(session, profile: profile)
                        if state.serverUnread(session, profile: profile) {
                            state.recordLocalRead(session, profile: profile)
                        }
                    }
                    return
                }
            }
            markSessionRead(session)
            return
        }
        // Hidden Bot Chats aren't in `readStateSessions` (`hidden=1`), so record
        // their seen watermark in the read ledger (#4366).
        if let sessionID = activeSessionId, let botIDs = botChatBadgeSessionIDs(for: sessionID) {
            // Under a sheet or a room it reads here, as before, but isn't
            // said to have been read to the user's other devices. Nor is a
            // saved copy, on its way or up: it may lack the newest reply.
            let shows = chatShownOnScreen == sessionID && !shownChatIsCovered
                && savedBotChatOpens == 0 && !showsOfflineChatCopy
            noteBotChatSeen(sessionIDs: botIDs, bot: shows ? botChatBadgeOwner(of: sessionID) : nil)
        }
    }

    /// The list closed over the open chat: it is seen again (#454), unless
    /// the list closed for another chat's open
    /// (dismissSidebarDrawer(opening:), chatListClosedForOpen).
    func noteChatUncovered() {
        noteActiveChatSeen(respectingMarks: true)
    }

    /// The user was looking at this chat until now (switched to another, or
    /// left the app): what the next listing reports for it, up to this moment,
    /// was seen.
    func noteChatLeft(_ sessionID: String?) {
        // The list covering it noted it already; what came after never
        // showed, until the hold on it ran out (chatListHoldExpired).
        guard isSceneActive, let sessionID,
              sessionID != chatLeftForList || chatListHoldExpired(for: sessionID) else { return }
        if let session = readStateSessions.first(where: { ([$0.id] + $0.alternateIds).contains(sessionID) }) {
            guard !chatReadState.isExplicitlyUnread(session, profile: activeProfile) else { return }
            let profile = activeProfile
            updateChatReadState { $0.markSeen(session, profile: profile, restamp: true) }
            return
        }
        if let botIDs = botChatBadgeSessionIDs(for: sessionID) {
            // Nor is a saved copy, which may lack the newest reply.
            let shown = activeRoomSurface == nil && !shownChatIsCovered && !showsOfflineChatCopy
            noteBotChatSeen(sessionIDs: botIDs, bot: shown ? botChatBadgeOwner(of: sessionID) : nil)
        }
    }

    /// The bot whose Bot Chat `sessionID` is, or nil for an ordinary chat.
    func botChatBadgeOwner(of sessionID: String) -> String? {
        botConversationProfile(for: sessionID) ?? botChatCopyOwner(openAs: sessionID)
    }

    /// All known session IDs for `sessionID` when it is a Bot Chat (its open
    /// ID, durable ID, roster canonical/resolved IDs, registry IDs, and kept
    /// Bot Chat copy IDs), or `nil` for an ordinary listed chat.
    func botChatBadgeSessionIDs(for sessionID: String) -> Set<String>? {
        guard let bot = botChatBadgeOwner(of: sessionID) else { return nil }
        var ids = chatOwnSessionIDs(for: sessionID)
        ids.insert(sessionID)
        for profile in botRoster where Self.profilesMatch(profile.name, bot) {
            for candidate in [profile.canonicalSession?.id, profile.canonicalSession?.resolvedID] {
                if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    ids.insert(trimmed)
                }
            }
        }
        for (id, owner) in botChatSessionProfiles where Self.profilesMatch(owner, bot) {
            ids.insert(id)
        }
        if let dashboardID = activeDashboardID,
           let rpcBot = ChatResumeStore.rpcProfileName(bot),
           let kept = keptBotChatCopies[Self.keptBotChatCopyKey(dashboardID: dashboardID, bot: rpcBot)] {
            ids.formUnion(kept.sessionIDs)
        }
        return ids.isEmpty ? nil : ids
    }

    /// Stamps `sessionIDs` as seen in the read ledger for the current dashboard
    /// so delivered Bot Chat notifications clear from the app icon badge (#4366).
    /// `bot`, whose Bot Chat it is, reads it on the user's other devices too
    /// (issue 5584).
    func noteBotChatSeen(sessionIDs: Set<String>, bot: String? = nil) {
        guard !sessionIDs.isEmpty else { return }
        let now = chatReadStateNow()
        updateChatReadState {
            $0.markBotChatSeen(sessionIDs: sessionIDs, at: now)
            if let bot { $0.keepUnsentBotRead(bot, at: now) }
        }
        if bot != nil { sendBotsReadSoon() }
    }

    /// Writes Hermes' shared read flag, which Desktop shows and clears too.
    /// Best-effort: a gateway without the flag (or a failed request) leaves
    /// Conduit's own read state working on its own.
    private func writeSessionUnreadFlag(_ session: SessionSummary, unread: Bool, profile: String) {
        guard let write = preparedUnreadFlagWrite(session, unread: unread, profile: profile) else { return }
        Task { await write() }
    }

    /// Records the write as pending now and returns the request to send.
    private func preparedUnreadFlagWrite(
        _ session: SessionSummary,
        unread: Bool,
        profile: String
    ) -> (@MainActor () async -> Void)? {
        guard let dashboardTicketBridge else { return nil }
        var generation: UInt64 = 0
        updateChatReadState { generation = $0.recordServerWrite(session, profile: profile, unread: unread) }
        let writtenGeneration = generation
        return { [weak self] in
            do {
                guard let self else { return }
                try await self.sendSessionMutation(
                    session.id,
                    body: ["unread": unread],
                    profile: profile,
                    bridge: dashboardTicketBridge
                )
            } catch {
                self?.updateChatReadState {
                    $0.discardServerWrite(session, profile: profile, generation: writtenGeneration)
                }
            }
        }
    }
}
