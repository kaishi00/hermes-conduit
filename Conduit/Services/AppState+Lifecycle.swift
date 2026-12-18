//
//  AppState+Lifecycle.swift
//  Conduit
//
//  Moved out of AppState.swift (issue 828): Lifecycle coordination;
//  Foreground observational refresh.
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Lifecycle coordination

    struct Reconciliation {
        let token: UUID
        let requestedSessionId: String
        var automaticSyncOperationID: UUID?
        var resolvedSessionId: String?
        /// Durable id an admitted resume explicitly established for this
        /// conversation (parsed from `stored_session_id` / `session_key`).
        /// Routing state only — it rebinds the conversation's runtime to a
        /// new stored key without ever looking like navigation.
        var resolvedDurableSessionId: String?
        var acceptedSessionIDs: Set<String>
        let acceptsAnySession: Bool
        let streamTextAtBoundary: String?
        let streamSessionIDAtBoundary: String?
        var bufferedEvents: [StreamEvent] = []
        /// The turn each buffered event named (`execution_generation`), in
        /// step with `bufferedEvents`, so a replay is told apart as live
        /// events are (`takeVoiceEventAfterCancel`).
        var bufferedGenerations: [Int?] = []
        /// The error-card facts each buffered `message.complete` carried, in
        /// step with `bufferedEvents`, so multiple failed completions inside
        /// one reconciliation boundary replay with their own diagnostics.
        var bufferedTurnFailures: [TurnFailure?] = []
        /// Runtime ids Hermes rebound the chat being opened to while it was
        /// away, routed to the screen before the open knew them (issue
        /// 2503), each with the chat on screen it was routed for: accepted,
        /// and kept when the resume narrows the set to that chat's ids only.
        var reboundSessionIDs: [String: String] = [:]
        /// Rebound ids the identity index has since bound to another chat:
        /// never accepted again by this open or the reconciles that carry
        /// it, an any-session one included, so that chat's words and cards
        /// stay out of every replay (#2612's review).
        var movedOnSessionIDs: Set<String> = []

        /// The rebound ids routed for the conversation a resume addressed
        /// (`ids`); one routed for an open this one overtook is dropped.
        static func rebound(_ rebound: [String: String], keptFor ids: Set<String>) -> [String: String] {
            rebound.filter { ids.contains($0.value) }
        }

        /// The moved-on ids a resume of the chat known by `ids` (and its
        /// durable ids, `durableIDs`) still turns away: one the identity
        /// index binds to that chat is its own, asked of the index first,
        /// since a stale catalog row can list an id under the wrong chat
        /// (#2613's review, issue 2619).
        static func movedOn(
            _ movedOn: Set<String>,
            keptFor ids: Set<String>,
            durableIDs: Set<String>,
            indexed: (String) -> String?
        ) -> Set<String> {
            movedOn.filter { id in
                if let durableID = indexed(id) { return !durableIDs.contains(durableID) }
                return !ids.contains(id)
            }
        }

        init(
            token: UUID,
            requestedSessionId: String,
            automaticSyncOperationID: UUID? = nil,
            resolvedDurableSessionId: String? = nil,
            acceptedSessionIDs: Set<String> = [],
            acceptsAnySession: Bool = false,
            streamTextAtBoundary: String? = nil,
            streamSessionIDAtBoundary: String? = nil,
            bufferedEvents: [StreamEvent] = [],
            bufferedGenerations: [Int?] = [],
            bufferedTurnFailures: [TurnFailure?] = [],
            reboundSessionIDs: [String: String] = [:],
            movedOnSessionIDs: Set<String> = []
        ) {
            self.token = token
            self.requestedSessionId = requestedSessionId
            self.automaticSyncOperationID = automaticSyncOperationID
            self.resolvedDurableSessionId = resolvedDurableSessionId
            self.acceptedSessionIDs = acceptedSessionIDs
            self.acceptsAnySession = acceptsAnySession
            self.streamTextAtBoundary = streamTextAtBoundary
            self.streamSessionIDAtBoundary = streamSessionIDAtBoundary
            self.bufferedEvents = bufferedEvents
            self.bufferedGenerations = bufferedGenerations
            self.bufferedTurnFailures = bufferedTurnFailures
            self.reboundSessionIDs = reboundSessionIDs
            self.movedOnSessionIDs = movedOnSessionIDs
        }

        /// Each buffered event with the turn it named and any error-card facts.
        var bufferedEntries: [(event: StreamEvent, generation: Int?, turnFailure: TurnFailure?)] {
            let generations = bufferedGenerations.count == bufferedEvents.count
                ? bufferedGenerations
                : Array(repeating: nil, count: bufferedEvents.count)
            let failures = bufferedTurnFailures.count == bufferedEvents.count
                ? bufferedTurnFailures
                : Array(repeating: nil, count: bufferedEvents.count)
            return bufferedEvents.indices.map { i in
                (event: bufferedEvents[i], generation: generations[i], turnFailure: failures[i])
            }
        }

        func accepts(_ sessionId: String) -> Bool {
            guard !sessionId.isEmpty, !movedOnSessionIDs.contains(sessionId) else { return false }
            if acceptsAnySession { return true }
            return acceptedSessionIDs.contains(sessionId)
                || sessionId == requestedSessionId
                || sessionId == resolvedSessionId
        }
    }

    struct PendingStreamingCompletion {
        let sessionId: String
        let messageId: String?
        let finalContent: String
        let reasoning: String?
        /// The row this turn's `message.interim` sealed with the final text
        /// already (`message.complete`'s `response_previewed` /
        /// `response_reused`); the completion settles onto it.
        let shownRowID: String?
        /// This completion finalizes a reply already settled into rows; it
        /// must leave whatever turn is running now alone.
        var keepsTurnState = false
        /// Error card facts for a failed turn (`status: "error"`), captured
        /// when the completion is scheduled so a racing `.messageStart` or
        /// later event cannot wipe it during the drain window.
        var turnFailure: TurnFailure? = nil
    }

    /// One live reasoning segment as projected to the UI: the identity and
    /// mount timestamp are fixed for the segment's lifetime, only `content`
    /// advances at display cadence. Rendering treats it exactly like a
    /// settled `.reasoning` row (same ThinkingCard presentation).
    struct LiveReasoningSegment: Equatable {
        let id: String
        let timestamp: String
        var content: String
    }

    static let quietReturnWindow: TimeInterval = 10

    struct ChatViewportTransition {
        let generation: UInt64
        var hasReplacement = false
        var expectedSessionKey: ChatScrollSessionKey?
        var expectedTranscriptRevision: UInt64?
    }

    /// What the navigation that began transition `generation` opens: a
    /// chat by its ids (a link, a push), or a bot's Bot Chat before Hermes'
    /// lookup names it (issue 4354).
    struct ChatScreenOpening: Equatable {
        enum Target: Equatable {
            case chat(Set<String>)
            case botChat(String)
        }
        let generation: UInt64
        let target: Target
        /// The dashboard it opens on: one id or bot name can name chats on
        /// two combined Hermes.
        let dashboardID: UUID?
        /// A profile switch the navigation lent its transition to replaced
        /// the chat on screen with the profile's last one, which isn't the
        /// chat it opens either: the note stays until that chat's own open
        /// replaces it, or the navigation ends.
        var heldThroughSwitch = false
    }

    struct AutomaticSyncOperation {
        let id: UUID
        let previousTurnState: TurnState
    }

    struct AutomaticReconnectOperation {
        let id: UUID
        let previousIsConnecting: Bool
        let previousTurnState: TurnState
    }

    /// A resume without explicit active-turn confirmation can restore a
    /// decision card from local presentation data. Keep the card in memory for
    /// this AppState so another foreground resume can still show it, but strip
    /// it from cache writes until Hermes confirms the turn. Scope the guard to
    /// the session/profile that produced it so a session switch cannot affect
    /// another session's presentation.
    struct PendingDecisionRestorationGuard {
        let profile: String
        let sessionID: String
        let pendingDecisionKeys: Set<String>
        let restoredAt: Date
        let messages: [ChatMessage]
    }

    struct SessionYoloWriteBaseline {
        let revisions: [ChatScrollSessionKey: UInt64]
    }

    /// Whether transport recovery (reconnect cycles and the post-connect
    /// sync they drive) may run. The phone scene being active is one such
    /// surface; a connected CarPlay Voice surface is another. In a car the
    /// phone is usually locked, so gating recovery on the phone scene alone
    /// left a socket lost during suspension dead for the whole drive and
    /// CarPlay reporting Voice unavailable.
    var canRunTransportRecovery: Bool {
        isSceneActive || isCarPlayVoiceSurfaceActive || isLockedVoiceSurfaceActive || isWatchVoiceCallActive || isNativeHermesCallActive
            || isShortcutSendRunning || isFloatingLiveCardPiPActive
    }

    var isShortcutSendRunning: Bool { shortcutSendsRunning > 0 || shortcutConnectHeld }

    /// A shortcut run ended. A connect still under way runs on until it
    /// lands or fails, however long that takes, so it settles its own state:
    /// a time limit would cut a slow one off and leave the same "connecting"
    /// behind. The hold starts nothing new, since every reconnect path waits
    /// while a connect is under way; the phone coming on screen settles it
    /// too.
    func endShortcutSend() {
        shortcutSendsRunning -= 1
        guard shortcutSendsRunning == 0, isConnecting, !isConnected, !shortcutConnectHeld else { return }
        shortcutConnectHeld = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            for await connecting in self.isConnectingValues.values where !connecting { break }
            self.shortcutConnectHeld = false
        }
    }

    /// A connect cut off off screen after its socket opened (the app left,
    /// or a call ended, at its next step) leaves the socket unpublished:
    /// Conduit reads as disconnected over a live socket until the phone
    /// comes on screen and publishes it. A shortcut run off screen publishes
    /// it the same way, then checks it like any quiet socket (#2164). The
    /// bootstrap that connect owes still waits for the phone.
    func publishOpenSocketOffScreen() {
        guard !isSceneActive, !isConnected, let client, client.isConnected else { return }
        noteConnectionStep("Open socket published for a shortcut")
        isConnected = true
        isConnecting = false
    }

    /// A transport whose handshake completed but whose post-connect bootstrap
    /// (profiles, Bot Mode roster, catalog sync + resume) was abandoned
    /// because the scene went inactive mid-connect — e.g. the Face ID
    /// success animation of a saved-credential restore outlives the
    /// handshake. The next `.active` on the SAME healthy client owes that
    /// bootstrap; the observational foreground probe alone never loads the
    /// catalog.
    ///
    /// The purpose follows the interrupted connect's own continuation: once
    /// the user takes ownership (the connect's automatic intent is cancelled
    /// or handed off), the owed sync is `.preserveCurrent`, never a replayed
    /// `.automaticReturn`.
    struct OwedPostConnectBootstrap {
        let client: HermesClient
        var purpose: ChatResumeSyncPurpose
        let automaticWorkToken: ChatResumeAutomaticWorkToken?
    }

    /// The dashboard's persisted transcript is richer than `session.resume`:
    /// it retains database timestamps, complete tool-call inputs, and other
    /// presentation fields. The resume RPC remains authoritative for live turn
    /// state and any in-flight projection.
    struct DashboardSessionCatalog {
        let sessions: [SessionSummary]
        /// True only when the dashboard returned a meaningful, terminal
        /// catalog. Empty or unusable responses must remain mergeable with
        /// the previous snapshot instead of evicting it.
        let isAuthoritative: Bool
        /// The walk read every page the budget allows and the host still had
        /// more rows: the list can't be confirmed whole, but it is as far as
        /// this cache reads. The next read waits out the cache lifetime
        /// instead of walking the same 25 pages again (issue 4081).
        let reachedPageBudget: Bool
    }

    /// A deferred catalog read that a newer read overtook. It publishes
    /// nothing and stays quiet: the newer read owns the list.
    struct CatalogReadSuperseded: LocalizedError {
        /// Plain words for a read that reports its failure (a pull whose
        /// commit lost to changes made meanwhile), never the type's name.
        var errorDescription: String? {
            AppLocalization.string("That was interrupted before it finished. Try again.")
        }
    }

    struct ProfileCatalogLoad {
        let sessions: [SessionSummary]
        /// A full read was due but only the newest page was read.
        let olderPagesDeferred: Bool
        /// The rows came through the catalog cache (the dashboard's list),
        /// so the list may show the cache's cron rows, which hold the
        /// best-ranked read's (#2759). The gateway's list doesn't fill the
        /// cache: its rows are listed as they are.
        var cronFromCache = false
        /// This read fetched the cron rows itself and committed them.
        var fetchedCron = false
        /// A cron read was due but left for after the chat this sync opens
        /// ahead of the list; the cached cron rows are listed meanwhile.
        var cronDeferred = false
    }

    /// Which catalog a full read reads: the same profile, dashboard and
    /// client.
    struct CatalogReadKey: Equatable {
        let profile: String
        let dashboardID: UUID?
        let client: ObjectIdentifier
    }

    /// A full catalog read under way. A read asked for meanwhile, for the
    /// same catalog, by a caller that doesn't need rows newer than the read
    /// already going out (the older pages after a chat sync, a live chat
    /// not listed yet, the read after opening a chat), waits for its answer
    /// instead of sending its own: after a switch to a busy dashboard all
    /// three went out within 1.5 s, each a 419-row list and a 200-row cron
    /// read of 1 to 2.5 s.
    @MainActor
    final class CatalogReadInFlight {
        let key: CatalogReadKey
        private var waiters: [UUID: CheckedContinuation<ProfileCatalogLoad, Error>] = [:]

        init(key: CatalogReadKey) {
            self.key = key
        }

        var joinedReads: Int { waiters.count }

        /// Waits for the read's answer. A cancelled joiner stops waiting
        /// with CancellationError; the read goes on for the others.
        func join() async throws -> ProfileCatalogLoad {
            let id = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        waiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.leave(id) }
            }
        }

        private func leave(_ id: UUID) {
            waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        }

        func finish(_ result: Result<ProfileCatalogLoad, Error>) {
            // Take the whole dictionary and never read `.values` off the
            // stored property: a Release build (Swift 6.4.2, whole-module)
            // fails SIL verification on `waiters.values` followed by a write,
            // even through `Array(waiters.values)`.
            let waiting = waiters
            waiters = [:]
            for (_, waiter) in waiting { waiter.resume(with: result) }
        }
    }

    /// The chat list's newest page going out (issue 2604): the live list's
    /// first page and the archived calls beside it. A newest-page read
    /// asked for meanwhile by a caller that may take a read already going
    /// out (`joinsReadInFlight`), for the same profile, dashboard and
    /// bridge, with nothing written, removed or committed since it went
    /// out (StartupReads.Fence), waits for its answer instead of sending
    /// the same requests: on a return the chat sync, the drawer's Cron
    /// list and the Tasks tab each read it. Each read still sends its own
    /// cron read when it needs one and commits on its own.
    @MainActor
    final class NewestCatalogPageRead {
        struct Key: Equatable {
            let profile: String
            let dashboardID: UUID?
            let bridge: ObjectIdentifier
        }

        let key: Key
        let fence: StartupReads.Fence
        /// The catalog read that sent it. A read that takes its answer
        /// commits under this number, so rows from when it went out never
        /// land over those of a read that started after it and committed.
        let read: UInt64
        private var task: Task<Void, Never>?
        private var waiters: [UUID: CheckedContinuation<DashboardSessionCatalog, Error>] = [:]
        private var result: Result<DashboardSessionCatalog, Error>?
        /// Stopped because nobody waited for it any more: a read asked for
        /// before it ends sends its own rather than take its cancellation.
        private var cancelled = false

        init(key: Key, fence: StartupReads.Fence, read: UInt64) {
            self.key = key
            self.fence = fence
            self.read = read
        }

        var waitingReads: Int { waiters.count }

        /// Whether a read asked for now under `fence` may take this one's
        /// answer: one sent while a write was still out may predate it.
        func serves(_ key: Key, fence: StartupReads.Fence) -> Bool {
            result == nil && !cancelled && self.key == key && self.fence.writesOut == 0 && self.fence == fence
        }

        /// Sends the read. `ended` runs as it ends, before any waiter
        /// hears, so nothing joins a read that has already answered.
        func start(
            _ fetch: @escaping @MainActor () async throws -> DashboardSessionCatalog,
            ended: @escaping @MainActor () -> Void
        ) {
            task = Task { @MainActor [weak self] in
                let result: Result<DashboardSessionCatalog, Error>
                do {
                    result = .success(try await fetch())
                } catch {
                    result = .failure(error)
                }
                ended()
                self?.finish(result)
            }
        }

        /// Waits for the answer. A cancelled waiter stops waiting with
        /// CancellationError; the read goes on for the others, and stops
        /// once nobody waits for it.
        func answer() async throws -> DashboardSessionCatalog {
            if let result { return try result.get() }
            let id = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if let result {
                        continuation.resume(with: result)
                    } else if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        waiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.leave(id) }
            }
        }

        private func leave(_ id: UUID) {
            guard let waiter = waiters.removeValue(forKey: id) else { return }
            waiter.resume(throwing: CancellationError())
            if waiters.isEmpty {
                cancelled = true
                task?.cancel()
            }
        }

        private func finish(_ result: Result<DashboardSessionCatalog, Error>) {
            self.result = result
            // The whole dictionary, never `.values` off the stored property
            // (see CatalogReadInFlight.finish).
            let waiting = waiters
            waiters = [:]
            for (_, waiter) in waiting { waiter.resume(with: result) }
        }
    }

    struct TitleGenerationSettings {
        let enabled: Bool
        let language: String?
    }

    static func localTimestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    static let reviewTimestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// Durable-owned presentation persistence: once the conversation's
    /// durable identity is positively established (a catalog-confirmed or
    /// admission-established canonical), the durable key is the only key
    /// presentation writes land under — runtime aliases are never
    /// re-persisted, so a flush can never recreate an alias copy that
    /// `consolidateUnderDurableKey` retired. Without a durable id
    /// (runtime-only conversations) the supplied ids pass through unchanged.
    static func durableOwnedPresentationIDs(
        _ ids: [String],
        durableSessionID: String?
    ) -> [String] {
        guard let durableSessionID = ChatScrollIdentityNormalization.sessionID(durableSessionID) else {
            return ids
        }
        // A lookup may need the whole alias set, but a WRITE does not: the
        // durable key owns the persisted record.
        return [durableSessionID]
    }

    func presentationCacheSessionIDs(for sessionID: String) -> [String] {
        Self.durableOwnedPresentationIDs(
            [
                sessionID,
                activeSessionId,
                reconciliation?.requestedSessionId,
                reconciliation?.resolvedSessionId
            ].compactMap { $0 },
            durableSessionID: activeChatScrollSessionIdentity.canonicalSessionID
        )
    }

    /// Hermes can omit UI-only fields from persisted history. Retain a bounded
    /// local record so a reload does not drop a timestamp or tool preview.
    func cacheMessagePresentation(for sessionIDs: [String] = []) {
        let ids = Self.durableOwnedPresentationIDs(
            sessionIDs + [
                activeSessionId,
                reconciliation?.requestedSessionId,
                reconciliation?.resolvedSessionId
            ].compactMap { $0 },
            durableSessionID: activeChatScrollSessionIdentity.canonicalSessionID
        )
        let restorationKeys: Set<String>? = {
            guard let restorationGuard = restoredPendingDecisionCardsAwaitingConfirmation,
                  restorationGuard.profile == presentationProfile(for: activeSessionId),
                  activeSessionId == restorationGuard.sessionID else {
                return nil
            }
            return restorationGuard.pendingDecisionKeys
        }()
        let cacheableMessages = restorationKeys.map {
            SessionPresentationCache.removingPendingDecisionPresentation(
                from: messages,
                matching: $0
            )
        } ?? messages
        let pendingDecisionKeys = SessionPresentationCache.pendingDecisionKeys(in: cacheableMessages)
        // Gateway-provided cards do not create a restoration guard, so keep
        // their bounded expiry marker across ordinary cache flushes as well.
        // Push-recorded cards (recordPendingDecision) live only in the store —
        // the in-memory transcript has never seen them — so union in the
        // store's pending keys or the flush would drop the card before the
        // notification-open resume merge could restore it.
        let storedPendingDecisionKeys = sessionPresentationCache.storedPendingDecisionKeys(
            profile: presentationProfile(for: activeSessionId),
            sessionIDs: ids
        )
        let pendingDecisionKeysToPreserve = restorationKeys
            ?? pendingDecisionKeys.union(storedPendingDecisionKeys)
        let preservePendingDecisionCards = restorationKeys == nil
            || !pendingDecisionKeys.isEmpty
            || !storedPendingDecisionKeys.isEmpty
        sessionPresentationCache.save(
            cacheableMessages,
            profile: presentationProfile(for: activeSessionId),
            sessionIDs: ids,
            preservePendingDecisionCards: preservePendingDecisionCards,
            unconfirmedPendingDecisionKeys: pendingDecisionKeysToPreserve
        )
    }

    /// Coalesces presentation-cache writes during streaming. Instead of
    /// serializing the entire message array to UserDefaults on every
    /// WebSocket frame (30+ times/sec), batch flushes at most once every
    /// 2 seconds (debounce), with a hard 5-second ceiling (max interval)
    /// so continuous streaming can never postpone a flush indefinitely.
    func schedulePresentationCacheFlush(for sessionId: String) {
        presentationCacheFlushTask?.cancel()
        // Capture the profile identity this deferred write belongs to. The
        // task only keeps the session ID immutable; everything else it reads
        // (messages, reconciliation IDs, restoration guards) is live state.
        // A chat opened in place on another combined dashboard writes under
        // its own profile, whichever runtime scheduled it.
        let scheduledProfile = farChat?.profile ?? activeProfile
        let scheduledEpoch = presentationCacheProfileEpoch
        let suspendForDebounce = presentationCacheDebounceSuspension
        let now = Date()
        let sinceLastFlush = lastPresentationCacheFlushDate
            .map { now.timeIntervalSince($0) }
            ?? .infinity
        // If 5s already elapsed since the last successful write, flush
        // immediately rather than scheduling another debounce.
        let delay: Duration = sinceLastFlush >= 5 ? .zero : .seconds(2)
        presentationCacheFlushTask = Task { [weak self] in
            do {
                try await suspendForDebounce(delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            // Stale-execution fence: if the app switched profiles while this
            // flush was parked, the captured session ID no longer describes
            // the live transcript, and writing through the now-active cache
            // namespace would cross-contaminate profiles. switchProfile also
            // flushes and cancels before switching; this guard keeps the
            // operation safe on its own so no caller can forget it.
            // Read on the chat on screen's own runtime, as it was scheduled:
            // another combined dashboard's for a chat opened in place there.
            self.presentationCacheFlushTask = nil
            // Its connection dropped while parked: the rows still save under
            // its own profile, as flushPendingPresentationCache's do.
            if case .unreachable = self.chatRuntimeRoute, let farChat = self.farChat {
                guard farChat.profile == scheduledProfile,
                      self.presentationCacheProfileEpoch == scheduledEpoch else { return }
                let standIn = DashboardRuntime()
                standIn.activeProfile = farChat.profile
                self.act(onRuntime: standIn) { self.cacheMessagePresentation(for: [sessionId]) }
                self.lastPresentationCacheFlushDate = Date()
                return
            }
            self.onChatRuntimeNow {
                // Its runtime moved to another profile (the kept socket
                // handed on, as in flushPendingPresentationCache): skip.
                if let farChat = self.farChat, farChat.dashboardID == self.activeDashboardID,
                   farChat.profile != self.activeProfile { return }
                guard self.activeProfile == scheduledProfile,
                      self.presentationCacheProfileEpoch == scheduledEpoch else { return }
                self.cacheMessagePresentation(for: [sessionId])
                self.lastPresentationCacheFlushDate = Date()
            }
        }
    }

    /// Keeps the process alive after suspension begins until the
    /// presentation cache's queued disk writes have landed, then the saved
    /// chats' (copies, held rows and the Chats list). Main actor only: both
    /// callbacks that end the task arrive on the main queue.
    func holdBackgroundTaskUntilCacheWritesLand() {
        let end = BackgroundTaskHold.begin("conduit.sessionPresentationCache.flush")
        let offlineChatCache = offlineChatCache
        // The connection history too: the timeline just kept is the one a
        // relaunch would otherwise never show.
        let connectionHistoryStore = connectionHistoryStore
        sessionPresentationCache.notifyWhenPendingWritesLand {
            offlineChatCache.notifyWhenPendingWritesLand {
                guard let connectionHistoryStore else { return end() }
                connectionHistoryStore.notifyWhenPendingWritesLand(end)
            }
        }
    }

    /// Flushes any pending presentation-cache write immediately (used on
    /// session switch, completion, and scene-phase change).
    func flushPendingPresentationCache(for sessionIDs: [String] = []) {
        presentationCacheFlushTask?.cancel()
        presentationCacheFlushTask = nil
        lastPresentationCacheFlushDate = Date()
        // Kept under the chat's own dashboard and profile: another combined
        // dashboard's for a chat opened in place there (AppState+FarChat.swift).
        if case .unreachable = chatRuntimeRoute, let farChat {
            // Its connection dropped: the rows still save under its own
            // profile. The offline and Bot Chat copies wait for a
            // connection, as they do on screen.
            let standIn = DashboardRuntime()
            standIn.activeProfile = farChat.profile
            act(onRuntime: standIn) { cacheMessagePresentation(for: sessionIDs) }
        } else {
            onChatRuntimeNow {
                // A far chat whose runtime has moved to another profile
                // (its kept socket handed on for the next chat) saved its
                // copies before the hand-off: never under the new profile.
                if let farChat, farChat.dashboardID == activeDashboardID, farChat.profile != activeProfile { return }
                cacheMessagePresentation(for: sessionIDs)
                recordOfflineChatCopy()
                keepBotChatCopy()
            }
        }
        // Kept while that chat is still the one on screen: a flush can run
        // while a bot open awaits its lookup.
        if outgoingBotChatCopyOwner?.sessionID != activeSessionId {
            outgoingBotChatCopyOwner = nil
        }
    }

    // MARK: - Foreground observational refresh

    /// Outcome of the read-only liveness probe for the active conversation.
    private enum ForegroundRuntimeProbe {
        /// A live runtime row matched the active session's identity.
        case live(LiveSessionStatus)
        /// The registry answered but listed no runtime for this session: the
        /// turn ended and its transport went away, or the gateway restarted.
        case absent
        /// The registry could not be read (older gateway, transient RPC
        /// failure). The caller falls back to the resume-based refresh.
        case unavailable(String)
    }

    /// Foreground recovery repairs the current conversation whenever one is
    /// visible. Automatic return is only appropriate when there is no current
    /// identity to preserve.
    var foregroundRecoveryPurpose: ChatResumeSyncPurpose {
        guard let activeSessionId,
              !activeSessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .automaticReturn
        }
        return .preserveCurrent
    }

    /// Completes the bootstrap an interrupted connect abandoned (see
    /// `owedPostConnectBootstrap`), on the retained healthy client: the same
    /// profiles + roster evidence, then the connect's own catalog sync and
    /// resume decision, then the ancillary loads. The rest of a combined
    /// group signs in once the open chat has opened, as on a connect (a
    /// Face ID launch's first connect is cut short by the unlock's inactive
    /// stretch and lands here); returns whether that pass ran, so the
    /// caller's own pass after it leaves a dashboard waiting on its retry.
    @discardableResult
    func runOwedPostConnectBootstrap(
        _ owed: OwedPostConnectBootstrap,
        reconciliationToken token: UUID,
        automaticWorkToken: ChatResumeAutomaticWorkToken?,
        isCurrent: @MainActor () -> Bool
    ) async -> Bool {
        let client = owed.client
        let profile = activeProfile
        func stillOwns() -> Bool {
            isCurrent() && self.client === client && activeProfile == profile
        }
        botRosterVerifiedForCurrentConnection = false
        // Beside the sync, as the connect path reads them: the early resume
        // goes out on the bots on hand or kept from this dashboard's last
        // read, and the list's own pick waits for these.
        let botEvidence = ConnectionBotsRead { [weak self] in
            guard let self else { return }
            async let profilesLoad: Void = self.loadChatResumeProfiles()
            async let rosterLoad: Void = self.loadChatResumeBotRoster()
            _ = await (profilesLoad, rosterLoad)
        }
        botEvidence.onChatOpened = { [weak self] in
            guard let self, self.client === client else { return }
            self.connectOtherCombinedDashboards()
        }
        let viewportTransitionGeneration = chatViewportTransitionGeneration
        let ownedAutomaticWorkToken = owed.purpose == .automaticReturn ? automaticWorkToken : nil
        var publishedCatalog = false
        let outcome = await withTaskCancellationHandler {
            await performSyncSession(
                purpose: owed.purpose,
                using: token,
                automaticWorkToken: ownedAutomaticWorkToken,
                botEvidence: botEvidence,
                onCatalogPublished: { publishedCatalog = true }
            )
        } onCancel: {
            Task { @MainActor in botEvidence.cancel() }
        }
        // A sync that stopped early still leaves the loads to finish.
        await botEvidence.value()
        // Same rule as the connect path: retired once the catalog was
        // published; otherwise still owed (a failed catalog load retries on
        // the next healthy foreground), as `.preserveCurrent` if the user
        // took ownership mid-sync.
        settleOwedPostConnectBootstrap(
            for: client,
            publishedCatalog: publishedCatalog,
            automaticWorkToken: ownedAutomaticWorkToken
        )
        guard stillOwns() else { return botEvidence.ranChatOpenedHook }
        // Mirror `synchronizeTransportContinuation`: an automatic return the
        // user overrode still repairs around the visible conversation.
        if outcome == .automaticIntentInvalidated,
           owed.purpose == .automaticReturn,
           chatViewportTransition == nil,
           chatViewportTransitionGeneration == viewportTransitionGeneration {
            var preservedPublishedCatalog = false
            _ = await performSyncSession(
                purpose: .preserveCurrent,
                using: nil,
                automaticWorkToken: nil,
                onCatalogPublished: { preservedPublishedCatalog = true }
            )
            settleOwedPostConnectBootstrap(
                for: client,
                publishedCatalog: preservedPublishedCatalog,
                automaticWorkToken: nil
            )
            guard stillOwns() else { return botEvidence.ranChatOpenedHook }
        }
        // Two independent reads, each guarding its own answer against a switch
        // while it was out: sent together, so the tail waits one round trip for
        // them, not two (issue 1727).
        async let busyInputModeRead: Void = loadChatResumeBusyInputMode(using: client)
        async let displayPreferencesRead: Void = loadChatResumeProfileDisplayPreferences()
        _ = await (busyInputModeRead, displayPreferencesRead)
        guard stillOwns() else { return botEvidence.ranChatOpenedHook }
        Task { await loadChatResumeSlashCommands() }
        Task { await refreshNotifierPluginStatus() }
        return botEvidence.ranChatOpenedHook
    }

    /// A healthy foreground transition must be observational, not a session
    /// replacement. `session.resume` is a session SWITCH upstream (switch_
    /// session), and the full sync path re-derives the target session,
    /// replaces the transcript, and resets the live reasoning projection — a
    /// harmless background→foreground cycle must not manufacture a semantic
    /// turn boundary. So the healthy-socket path first probes the gateway's
    /// in-memory runtime registry (`session.active_list`), which upstream
    /// guarantees does not resume, focus, or mutate a session, and only falls
    /// back to `session.resume` when the registry proves the live runtime is
    /// gone (or cannot answer).
    func refreshForegroundOnHealthyTransport(
        using client: HermesClient,
        probeRead: Task<ForegroundRuntimeRowsRead, Never>? = nil,
        freshnessCheckArmed: Bool,
        reconciliationToken token: UUID,
        automaticWorkToken: ChatResumeAutomaticWorkToken?
    ) async {
        guard foregroundRefreshOwnsReconciliation(token),
              automaticChatResumeWorkIsCurrent(automaticWorkToken) else {
            settleReconciliation(token)
            return
        }
        let requestedSessionID = activeSessionId
        // A foreground recovery is repairing the conversation already on
        // screen. It must never use automatic-return fallback selection while
        // that conversation still has an identity: a transient catalog gap or
        // stale saved id would otherwise replace it with an unrelated chat.
        let recoveryPurpose = foregroundRecoveryPurpose
        let probe: ForegroundRuntimeProbe
        if let requestedSessionID {
            probe = await probeForegroundRuntime(
                requestedSessionID: requestedSessionID,
                using: client,
                alreadyReading: probeRead
            )
        } else {
            probe = .absent
        }
        guard foregroundRefreshOwnsReconciliation(token),
              automaticChatResumeWorkIsCurrent(automaticWorkToken) else {
            settleReconciliation(token)
            return
        }
        // Scene-transition evidence. The arming flag was consumed at the
        // `.active` transition itself (one foreground return pays the check;
        // dips stay observational). The pre-suspension running set is read
        // but never cleared here: the next real transition overwrites it, so
        // a token-rotated refresh cannot consume evidence a newer refresh
        // still needs. A working/waiting row matching the pre-suspension
        // running set continues a turn Conduit already owns; without that
        // match, liveness alone says nothing about whether the local
        // transcript saw the activity, and a real background interval may
        // have hidden persisted turns from another surface entirely.
        let preSuspensionRunningIDs = preSuspensionTurnRunningSessionIDs
        switch probe {
        case let .live(row):
            if row.status == "starting" {
                // Runtime present, liveness inconclusive: "starting" also
                // covers promptless agent pre-warm (session.create / cold
                // resume) and transiently masks a running turn during the
                // build window, so it proves neither busy nor idle. Live
                // events own the next edge; never manufacture a resume here.
                // A transitional state (.synchronizing / .reconnecting) left
                // by an aborted recovery attempt is NOT valid stream-owned
                // state, though: normalize it to a usable neutral baseline
                // (starting is never classified as running) so the composer
                // cannot stay disabled indefinitely — and a newer buffered
                // busy edge still wins during the boundary replay.
                lifecycleLog.notice(
                    "Foreground refresh: probe=starting session=\(requestedSessionID ?? "-", privacy: .private(mask: .hash)) → observation-only, transitional state normalized"
                )
                if turnState == .synchronizing || turnState == .reconnecting {
                    setRunning(false)
                }
                noteConnectionStep("\(ConnectionTimeline.chatCurrentLabel), its runtime starting")
                settleForegroundBoundary(token, automaticWorkToken: automaticWorkToken)
            } else if row.isRunning {
                let acceptedIDs = acceptedIdentitySessionIDs(
                    forRequested: requestedSessionID ?? ""
                )
                let continuesLocalTurn = !preSuspensionRunningIDs.isDisjoint(with: acceptedIDs)
                if row.status == "waiting", !Self.hasPendingDecision(in: messages) {
                    // Waiting is a committed busy state, but it normally
                    // represents an answerable approval or clarification.
                    // A registry probe alone cannot restore the missing card,
                    // so re-resume the current conversation authoritatively.
                    lifecycleLog.notice(
                        "Foreground refresh: probe=waiting without visible decision → authoritative resume"
                    )
                    await syncSession(
                        purpose: recoveryPurpose,
                        using: token,
                        automaticWorkToken: automaticWorkToken
                    )
                } else if !freshnessCheckArmed {
                    // Overlay-dip semantics: the socket survived the dip and
                    // live events kept the transcript current, so the
                    // observational adopt stands without a transcript read.
                    if !messages.isEmpty {
                        lifecycleLog.notice(
                            "Foreground refresh: probe=live status=\(row.status, privacy: .public) session=\(requestedSessionID ?? "-", privacy: .private(mask: .hash)) → observation-only adopt (unarmed)"
                        )
                        adoptForegroundRunningState(
                            reconciliationToken: token,
                            automaticWorkToken: automaticWorkToken
                        )
                    } else {
                        // A running runtime over an empty local transcript
                        // means this surface never hydrated (failed resume,
                        // or the turn was started from another surface):
                        // attach through the full refresh, whose resume
                        // returns the live projection.
                        lifecycleLog.notice(
                            "Foreground refresh: probe=live localTranscript=empty → resume refresh (attach live projection)"
                        )
                        await syncSession(
                            purpose: recoveryPurpose,
                            using: token,
                            automaticWorkToken: automaticWorkToken
                        )
                    }
                } else if continuesLocalTurn, !messages.isEmpty {
                    // Same-session working is NOT same-turn proof: Turn A can
                    // complete and Turn B start in the SAME session while
                    // Conduit was suspended. One bounded tail read proves
                    // continuity — an unchanged verdict keeps the zero-resume
                    // fast path; anything else takes the authoritative
                    // attach below (which owns the in-flight projection).
                    await reconcileForegroundCrossSurfaceActivity(
                        livenessIsRunning: true,
                        requestedSessionID: requestedSessionID ?? "",
                        probeRow: row,
                        reconciliationToken: token,
                        automaticWorkToken: automaticWorkToken
                    )
                } else {
                    // Working without turn-continuity evidence after a real
                    // background: a turn this device never owned. Persisted
                    // history alone cannot supply the in-flight assistant/
                    // reasoning projection, so attach authoritatively — the
                    // compact resume fast-path returns the live projection
                    // and the reconcile merges the persisted prefix.
                    lifecycleLog.notice(
                        "Foreground refresh: probe=live status=\(row.status, privacy: .public) session=\(requestedSessionID ?? "-", privacy: .private(mask: .hash)) → authoritative attach (remote running turn)"
                    )
                    await syncSession(
                        purpose: recoveryPurpose,
                        using: token,
                        automaticWorkToken: automaticWorkToken
                    )
                }
            } else if turnState.isRunning {
                // The turn ended while the app was suspended and the idle edge
                // was missed. Presentation recovery needs the authoritative
                // bounded transcript refresh, which is allowed to resume
                // because nothing is running anymore.
                lifecycleLog.notice(
                    "Foreground refresh: probe=idle localTurn=running → resume refresh (turn ended while away)"
                )
                await syncSession(
                    purpose: recoveryPurpose,
                    using: token,
                    automaticWorkToken: automaticWorkToken
                )
            } else if freshnessCheckArmed {
                // Authoritative idle after a real background: the runtime
                // being idle does not prove the local transcript saw
                // everything persisted while Conduit was away. One bounded
                // persisted-tail read decides between the observational idle
                // adoption and merging the missed rows.
                await reconcileForegroundCrossSurfaceActivity(
                    livenessIsRunning: false,
                    requestedSessionID: requestedSessionID ?? "",
                    probeRow: row,
                    reconciliationToken: token,
                    automaticWorkToken: automaticWorkToken
                )
            } else {
                adoptForegroundAuthoritativeIdle(
                    token: token,
                    automaticWorkToken: automaticWorkToken
                )
            }
        case .absent:
            // No live runtime for this session: either the turn completed and
            // the registry reaped it while the transport was away, or the
            // gateway restarted and the runtime id is gone. Both need the
            // resume-based refresh to reattach (or recover completed work).
            // `session.resume` reuses a live runtime when one exists, so this
            // cannot create a duplicate runtime for a session that is alive.
            lifecycleLog.notice(
                "Foreground refresh: probe=absent → resume refresh (runtime not live)"
            )
            await syncSession(
                purpose: recoveryPurpose,
                using: token,
                automaticWorkToken: automaticWorkToken
            )
        case let .unavailable(reason):
            // Older gateway or transient registry failure: keep the proven
            // resume-based refresh rather than guessing.
            lifecycleLog.notice(
                "Foreground refresh: probe unavailable (\(reason, privacy: .private)) → resume refresh"
            )
            await syncSession(
                purpose: recoveryPurpose,
                using: token,
                automaticWorkToken: automaticWorkToken
            )
        }
    }

    /// The ids of every `session.active_list` row still running or about to
    /// (working, waiting, starting): what a turn's Live Activity is settled
    /// against. Idle rows are sessions with no turn.
    nonisolated static func liveTurnSessionIDs(_ rows: [LiveSessionStatus]) -> Set<String> {
        var ids = Set<String>()
        for row in rows where row.status != "idle" {
            for id in [row.runtimeSessionId, row.storedSessionId] where !id.isEmpty { ids.insert(id) }
        }
        return ids
    }

    /// Reads the live registry once more after `registryAbsenceSpan`, so a
    /// turn whose chat a one-off read found absent is settled even with the
    /// chat list's poll off screen. One at a time: a read already waiting
    /// settles every absence seen meanwhile.
    func scheduleLiveTurnRegistryRecheck() {
        guard liveTurnRegistryRecheck == nil else { return }
        liveTurnRegistryRecheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(LiveTurnActivities.registryAbsenceSpan + 1))
            guard let self, !Task.isCancelled else { return }
            // Cleared first, so this read can ask for the next one.
            self.liveTurnRegistryRecheck = nil
            await self.refreshLiveSessionStatuses()
        }
    }

    /// `session.active_list` rows are the gateway's live registry: every row
    /// naming both a runtime and a stored id is fresh authoritative routing
    /// evidence (the same authority class as a catalog snapshot), recorded
    /// through the explicit authoritative rebind. The write is strictly
    /// OBSERVATIONAL — recording rows never mutates the selected
    /// conversation, and the healthy-foreground rule (observe the registry,
    /// never resume without cause) is untouched.
    func recordActiveListEvidence(_ rows: [LiveSessionStatus], profile: String) {
        // Every active_list read is a full snapshot of the profile's live
        // registry, so it also drives the chat list's Working / Needs input
        // state (#454).
        if profile == activeProfile {
            let index = SessionLiveStatusIndex(rows: rows)
            // Assigned only when a row's status can change: every publish
            // redraws the chat list, and an empty registry reads the same
            // under either profile (a switch's first poll lands in its
            // slide-in).
            if index != liveSessionStatusIndex
                || (liveSessionStatusProfile != profile && !index.statusByID.isEmpty) {
                liveSessionStatusIndex = index
            }
            liveSessionStatusProfile = profile
        }
        // Lock Screen progress of a turn that ended unseen (#605).
        if liveTurnActivitiesRegistrySnapshot(Self.liveTurnSessionIDs(rows), profile, activeDashboardID?.uuidString) {
            scheduleLiveTurnRegistryRecheck()
        }
        for row in rows {
            conversationIdentityIndex.recordAuthoritative(
                runtimeID: row.runtimeSessionId,
                durableID: row.storedSessionId,
                profile: profile,
                source: .activeList
            )
        }
    }

    /// One `session.active_list` read, with the connection it was asked
    /// on: rows from before a server change must not count.
    struct ForegroundRuntimeRowsRead: Sendable {
        let rows: Result<[LiveSessionStatus], Error>
        let profile: String
        let serverIdentity: String?
    }

    /// Starts the registry read now, so the foreground's health ping and
    /// this read share one round trip (issue 1727). Reading has no side
    /// effects; the rows are judged in `probeForegroundRuntime`.
    func startForegroundRuntimeRowsRead(using client: HermesClient) -> Task<ForegroundRuntimeRowsRead, Never> {
        let profile = activeProfile
        let serverIdentity = defaults.string(forKey: Self.chatResumeServerIdentityKey)
        let probeActiveSessions = chatResumeLifecycleOperations.probeActiveSessions
        return Task { @MainActor in
            let rows: Result<[LiveSessionStatus], Error>
            do {
                if let probeActiveSessions {
                    rows = .success(try await probeActiveSessions(client))
                } else {
                    rows = .success(try await client.activeSessions())
                }
            } catch {
                rows = .failure(error)
            }
            return ForegroundRuntimeRowsRead(rows: rows, profile: profile, serverIdentity: serverIdentity)
        }
    }

    /// Read-only registry probe for the active conversation. Matches a row by
    /// ANY identity the conversation is known under (requested, stored, and
    /// runtime aliases), so a runtime-id rotation cannot be mistaken for a
    /// dead runtime while the catalog already knows the alias.
    /// `alreadyReading` is a read the foreground started beside its health
    /// ping; without one the probe reads now.
    private func probeForegroundRuntime(
        requestedSessionID: String,
        using client: HermesClient,
        alreadyReading: Task<ForegroundRuntimeRowsRead, Never>? = nil
    ) async -> ForegroundRuntimeProbe {
        let reading = alreadyReading ?? startForegroundRuntimeRowsRead(using: client)
        let read = await withTaskCancellationHandler {
            await reading.value
        } onCancel: {
            reading.cancel()
        }
        do {
            let rows = try read.rows.get()
            // Currency fence: rows observed before a SERVER change must not
            // repopulate the index scope that change cleared. The fence is
            // the committed server identity — the exact boundary
            // prepareChatResumeForConnection uses — so a same-server client
            // replacement (reconnect, possibly re-addressed) stays valid
            // while a real server switch discards its in-flight rows.
            guard read.profile == activeProfile,
                  defaults.string(forKey: Self.chatResumeServerIdentityKey) == read.serverIdentity else {
                noteConnectionStep("Running chats set aside: the connection changed meanwhile")
                return .unavailable("Probe superseded by connection change")
            }
            recordActiveListEvidence(rows, profile: read.profile)
            let acceptedIDs = acceptedIdentitySessionIDs(forRequested: requestedSessionID)
            // In the timeline: a chat Hermes no longer runs is opened
            // again, one it still runs is only checked.
            let row = rows.first {
                acceptedIDs.contains($0.runtimeSessionId) || acceptedIDs.contains($0.storedSessionId)
            }
            noteConnectionStep("Running chats, \(rows.count) rows: this chat \(row?.status ?? "not among them")")
            if let row { return .live(row) }
            return .absent
        } catch {
            noteConnectionStep("Running chats", error: error)
            return .unavailable(UserFacingError.message(for: error))
        }
    }

    /// Every identity the active conversation answers to: the requested id,
    /// its canonical stored id, and the catalog's confirmed aliases.
    func acceptedIdentitySessionIDs(forRequested requestedSessionID: String) -> Set<String> {
        var ids = knownSessionIDs(for: requestedSessionID)
        ids.insert(requestedSessionID)
        if let canonical = canonicalSessionID(for: requestedSessionID) {
            ids.insert(canonical)
        }
        if let activeSessionId {
            ids.insert(activeSessionId)
        }
        return ids
    }

    /// Adopts an authoritative running state WITHOUT replacing any
    /// presentation state: no transcript swap, no streaming-buffer reset, no
    /// reasoning-segment reset. Ordering: the probe snapshot is the OLDER
    /// observation, so it establishes the running baseline FIRST; the buffered
    /// events captured while the foreground reconciliation boundary was open
    /// are replayed SECOND — they arrived after the snapshot was taken and the
    /// newest authoritative edge must win (a buffered sessionBusy(false) or
    /// completion therefore settles the turn instead of being overwritten back
    /// to running). applyStreamEvent's active-session gate still applies. The
    /// boundary settles last.
    func adoptForegroundRunningState(
        reconciliationToken token: UUID,
        automaticWorkToken: ChatResumeAutomaticWorkToken?
    ) {
        guard token == shownChat.reconciliationToken else { return }
        noteConnectionStep("\(ConnectionTimeline.chatCurrentLabel), its reply still coming")
        // Probe baseline (older observation).
        setRunning(true)
        turnStateIsStale = false
        // Newer live edges win over the snapshot.
        replayForegroundBufferedEntries()
        _ = settleReconciliationAndPublish(token, automaticWorkToken: automaticWorkToken)
    }

    /// The foreground boundary's buffered events, newer live edges over the
    /// baseline, less any under a rebound id Hermes has since given another
    /// chat (#2613's review).
    func replayForegroundBufferedEntries() {
        // A rebind recorded during the probe with no stream event since:
        // asked of the index again before the replay (issue 2619).
        for id in (reconciliation?.reboundSessionIDs.keys).map(Array.init) ?? [] {
            _ = dropReboundIDIfMovedOn(id)
        }
        let open = reconciliation
        for entry in open?.bufferedEntries ?? []
        where open?.movedOnSessionIDs.contains(sessionID(for: entry.event)) != true {
            applyNumberedStreamEvent(
                entry.event,
                turnGeneration: entry.generation,
                turnFailure: entry.turnFailure
            )
        }
    }

    /// Replays the events buffered while the foreground reconciliation
    /// boundary was open — newer live edges win over any baseline the caller
    /// just adopted — then settles the boundary. Used when the registry answer
    /// is inconclusive ("starting", so the local state stays stream-owned) and
    /// after the authoritative-idle adoption, where the caller establishes the
    /// idle baseline first.
    func settleForegroundBoundary(
        _ token: UUID,
        automaticWorkToken: ChatResumeAutomaticWorkToken?
    ) {
        guard token == shownChat.reconciliationToken else { return }
        replayForegroundBufferedEntries()
        _ = settleReconciliationAndPublish(token, automaticWorkToken: automaticWorkToken)
    }

    /// Adopts an authoritative idle observation: the registry says this
    /// runtime is idle, so a transitional state (.synchronizing /
    /// .reconnecting) left behind by an aborted recovery attempt cannot
    /// survive a healthy-socket foreground cycle — the observational refresh
    /// must still end with a usable composer. setRunning(false) is idempotent
    /// for .idle and preserves an unsupportedGateway marker. The adopted idle
    /// is the OLDER observation: events buffered while the boundary was open
    /// are newer live edges and must win (a busy edge that raced the probe
    /// re-owns the state) before the boundary settles and discards them.
    func adoptForegroundAuthoritativeIdle(
        token: UUID,
        automaticWorkToken: ChatResumeAutomaticWorkToken?
    ) {
        lifecycleLog.notice("Foreground refresh: probe=idle → adopt idle")
        if token == shownChat.reconciliationToken {
            noteConnectionStep(ConnectionTimeline.chatCurrentLabel)
        }
        setRunning(false)
        turnStateIsStale = false
        settleForegroundBoundary(token, automaticWorkToken: automaticWorkToken)
    }
}
