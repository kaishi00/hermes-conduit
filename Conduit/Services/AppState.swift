//
//  AppState.swift
//  Conduit
//
//  The session snapshot returned by Hermes is the source of truth for a turn.
//  Stream events enrich that snapshot, but never replace it with a guess after
//  foregrounding, reconnecting, or launching the app again.
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

let sessionCatalogLog = Logger(subsystem: "com.milim.relay", category: "SessionCatalog")
let titleGenerationLog = Logger(subsystem: "com.milim.relay", category: "TitleGeneration")
let sessionYoloLog = Logger(subsystem: "com.milim.relay", category: "SessionYolo")
/// Foreground/turn-lifecycle decisions: why a refresh chose observation vs
/// resume, and how prompt submissions were classified. Ids only — never
/// prompt text, credentials, or message content.
let lifecycleLog = Logger(subsystem: "com.milim.relay", category: "TurnLifecycle")
/// Server-replacement speech retirement: which speech operations were live
/// when the outgoing server's ownership was revoked. Ids and booleans only —
/// never prompt text, credentials, or speech content.
let speechOwnershipLog = Logger(subsystem: "com.milim.relay", category: "SpeechOwnership")

/// A voice lookup keeps the call's actual dashboard, consent owner and bot
/// speaker. Moving the UI to another profile/dashboard does not move a call.
/// Each request pins the current authenticated bridge for this dashboard.
@MainActor
final class GPTLiveAutomaticMemoryBinding {
    let dashboardID: UUID?
    let profile: String
    let speakerProfile: String
    private let setupID: UUID
    private let speakerStart: UUID
    private let baseURL: String
    private let bridgeDashboardID: UUID?
    private weak var setupBridge: DashboardTicketBridge?
    let client: GeminiLiveTokenClient

    init?(_ state: AppState) {
        guard let bridge = state.callBridge else { return nil }
        self.dashboardID = state.voiceCallDashboardID
        self.profile = state.voiceCallProfile
        let speaker = state.voiceCallSpeakerProfile
        self.speakerProfile = speaker
        self.setupID = state.gptLiveMemorySetup
        self.speakerStart = state.liveCallSpeakerStart
        self.baseURL = bridge.baseURL
        self.bridgeDashboardID = bridge.dashboardID
        self.setupBridge = bridge
        self.client = GeminiLiveTokenClient(bridge: bridge, profile: { speaker })
    }

    private func matchesScope(_ state: AppState) -> Bool {
        state.callIsConnected && matchesIdentity(state)
    }

    private func matchesIdentity(_ state: AppState) -> Bool {
        state.voiceCallDashboardID == dashboardID
            && state.voiceCallProfile == profile
            && state.voiceCallSpeakerProfile == speakerProfile
            && state.liveCallSpeakerStart == speakerStart
            && state.gptLiveMemorySetup == setupID
    }

    func matchesCall(_ state: AppState) -> Bool {
        guard let setupBridge else { return false }
        return matchesScope(state) && state.callBridge === setupBridge
    }

    /// The same call for its offer, which goes over the bridge's HTTP: the
    /// chat socket dropping while the offer waits for cookies or the page
    /// leaves the bridge as it was, so it doesn't end the call (issue 5149).
    func matchesOffer(_ state: AppState) -> Bool {
        guard let setupBridge else { return false }
        return matchesIdentity(state) && state.callBridge === setupBridge
    }

    func recallBridge(_ state: AppState) -> DashboardTicketBridge? {
        guard matchesScope(state), let bridge = state.callBridge,
              bridge.baseURL == baseURL, bridge.dashboardID == bridgeDashboardID,
              state.callVoicePreferences.gptLiveMemory == true,
              state.gptLiveMemoryContext?.canRecall == true,
              LiveVoiceProviderConsent.missing(.gptLive) == nil else { return nil }
        return bridge
    }

    func mayRecall(_ state: AppState) -> Bool {
        recallBridge(state) != nil
    }
}

@MainActor
final class AppState: ObservableObject {

    /// A confirmed End terminal outlives the Code page that asked for it (CodeEndGate).
    let codeEndGate = CodeEndGate()

    // MARK: - Connection

    /// The dashboard on screen's live state (`DashboardRuntime`): its
    /// connection so far. Its changes publish as AppState's
    /// (`runtimeOnScreenChanges`).
    @Published private(set) var runtimeOnScreen = DashboardRuntime()
    /// The runtime the app acts on: the one on screen, except while another
    /// dashboard's answer or event applies to its own (`act(onRuntime:)`,
    /// or `actAcrossAwaits(onRuntime:)`).
    var shownRuntime: DashboardRuntime { runtimeInScope ?? RuntimeScope.runtime ?? runtimeOnScreen }
    /// Another dashboard's runtime while its answer or event applies
    /// synchronously; `RuntimeScope.runtime` holds one across awaits.
    var runtimeInScope: DashboardRuntime?
    /// The dashboard of `runtimeInScope`.
    var dashboardIDInScope: UUID?
    /// Whether the app acts on the dashboard on screen: what reacts on
    /// screen (the forwarders' side effects) runs only then.
    var actingOnRuntimeOnScreen: Bool { shownRuntime === runtimeOnScreen }
    var runtimeOnScreenChanges: AnyCancellable?
    /// The combined dashboard whose chat is on screen when it isn't the
    /// dashboard on screen's (no-switch stage 2): opened in that
    /// dashboard's scope, it reads, streams and sends on that dashboard's
    /// own runtime (AppState+FarChat.swift). Nil for the dashboard on
    /// screen's chat, or none.
    var farChat: FarChatOwner? {
        didSet {
            guard farChat != oldValue else { return }
            // Its runtime's changes (connected, its client) redraw the chat.
            republishRuntime(farChat.flatMap { runtime(for: $0.dashboardID) }, for: Self.farChatSurface)
            // Messages its dashboard left waiting come back as drafts, as on
            // a visit there.
            if let farChat, farChat.dashboardID != oldValue?.dashboardID {
                restorePendingSendsLeftBehind(dashboardID: farChat.dashboardID)
            }
            // It draws and sends by its own dashboard's settings.
            noteFarChatSettings()
        }
    }
    /// Other dashboards' runtimes a surface shows (a far group chat), whose
    /// changes publish as AppState's while it does, keyed by the surface.
    var surfaceRuntimeChanges: [String: (runtime: ObjectIdentifier, changes: AnyCancellable)] = [:]
    /// A far group chat's media readers, one per dashboard and profile, so
    /// its rows compare equal from one draw to the next.
    var farRoomMediaResolvers: [String: GatewayMediaDataURLResolver] = [:]

    var connection: HermesConnection? {
        get { shownRuntime.connection }
        set {
            let oldValue = shownRuntime.connection
            shownRuntime.connection = newValue
            guard actingOnRuntimeOnScreen else { return }
            if oldValue?.baseUrl != connection?.baseUrl {
                agentSettings.leave(scope: agentSettingsScope)
                presentedScreens.leave()
            }
        }
    }
    var client: HermesClient? {
        get { shownRuntime.client }
        set {
            let oldValue = shownRuntime.client
            shownRuntime.client = newValue
            guard actingOnRuntimeOnScreen else { return }
            // Jobs restored before this client existed name their profiles
            // on it, so a cancel or submit about one reaches its profile
            // (#2626's review).
            if client != nil, client !== oldValue, voiceJobLedgerRestoredKey != nil { noteVoiceJobProfiles() }
        }
    }
    var isConnected: Bool {
        get { shownRuntime.isConnected }
        set {
            let oldValue = shownRuntime.isConnected
            shownRuntime.isConnected = newValue
            if newValue && !oldValue { watchMemoryOutbox.flush() }
            guard actingOnRuntimeOnScreen else {
                // A far chat's waiting message goes once its own dashboard
                // connects: this covers a flip written through here in its
                // scope; a quiet sign-in's goes by resumeFarChatAfterReconnect's
                // refresh. Checked from the screen's scope as always.
                if oldValue != newValue, farChat?.dashboardID == activeDashboardID {
                    RuntimeScope.$runtime.withValue(nil) {
                        RuntimeScope.$dashboardID.withValue(nil) { schedulePendingComposerSendCheck() }
                    }
                }
                return
            }
            if isConnected {
                if widgetAwaitingInteractiveAuthenticationDashboardID == activeDashboardID {
                    widgetAwaitingInteractiveAuthenticationDashboardID = nil
                }
                widgetLaunchCoordinator.readinessChanged()
                // Back from a drop or a gateway restart: the list reads at
                // once rather than waiting out a long backoff step.
                if !oldValue {
                    noteChatListInteraction()
                    // A new connection is a new run of tries: what the last
                    // one spent doesn't leave this one without retries.
                    groupChatProbeRetry.succeeded()
                    botRosterRetry.succeeded()
                }
            }
            if oldValue != isConnected { schedulePendingComposerSendCheck() }
            // Nothing left to keep answering pings for off screen.
            if oldValue, !isConnected { backgroundConnectionGrace.end() }
        }
    }
    var isConnecting: Bool {
        get { shownRuntime.isConnecting }
        set { shownRuntime.isConnecting = newValue }
    }
    /// The dashboard on screen's `isConnected` as it changes, following the
    /// runtime on screen (as `$isConnected` did).
    var isConnectedValues: AnyPublisher<Bool, Never> {
        $runtimeOnScreen.map { $0.$isConnected }.switchToLatest().eraseToAnyPublisher()
    }
    /// What the dashboard on screen's plugin serves, as it changes.
    var notifierPluginValues: AnyPublisher<NotifierPluginStatus, Never> {
        $runtimeOnScreen.map { $0.$notifierPlugin }.switchToLatest().eraseToAnyPublisher()
    }
    /// The dashboard on screen's `isConnecting` as it changes.
    var isConnectingValues: AnyPublisher<Bool, Never> {
        $runtimeOnScreen.map { $0.$isConnecting }.switchToLatest().eraseToAnyPublisher()
    }
    /// The profile on screen as it changes (as `$activeProfile` did).
    var activeProfileValues: AnyPublisher<String, Never> {
        $runtimeOnScreen.map { $0.$activeProfile }.switchToLatest().eraseToAnyPublisher()
    }
    /// The dashboard on screen's Chats list rows as they change.
    var sessionsValues: AnyPublisher<[SessionSummary], Never> {
        $runtimeOnScreen.map { $0.$sessions }.switchToLatest().eraseToAnyPublisher()
    }
    /// The dashboard on screen's roster as it changes.
    var botRosterValues: AnyPublisher<[BotProfile], Never> {
        $runtimeOnScreen.map { $0.$botRoster }.switchToLatest().eraseToAnyPublisher()
    }
    /// Which chat is the dashboard on screen's Pulse home, as it changes.
    var pulseHomeChatIDValues: AnyPublisher<String?, Never> {
        $runtimeOnScreen.map { $0.$pulseHomeChatID }.switchToLatest().eraseToAnyPublisher()
    }
    /// The dashboard on screen's Bots phase as it changes.
    var botModePhaseValues: AnyPublisher<BotModePhase, Never> {
        $runtimeOnScreen.map { $0.$botModePhase }.switchToLatest().eraseToAnyPublisher()
    }
    /// A failed sign-in refresh or ticket kept quiet during those retries,
    /// shown once they have failed, by the next ticket or by a readiness
    /// probe the gateway doesn't answer (#1624).
    var quietReconnectFailure: Error? {
        get { shownRuntime.quietReconnectFailure }
        set { shownRuntime.quietReconnectFailure = newValue }
    }
    /// Renewals that have failed quietly since the last one worked. Counted
    /// apart from the backoff's attempts, which a network change resets, so
    /// a link that keeps changing still surfaces the failure.
    var quietRenewalFailures: Int {
        get { shownRuntime.quietRenewalFailures }
        set { shownRuntime.quietRenewalFailures = newValue }
    }
    /// Moves on at a Sign Out of the dashboard location sharing is bound
    /// to, so a host pass read before it isn't saved after it (issue 2482).
    var locationHostPassGeneration = 0
    /// A Reconnect someone asked for (the button, Settings, a gateway
    /// restart) shows its failure at once, as before #1624: it is an
    /// answer they are waiting for, not a resume.
    var surfacesRenewalFailureAtOnce: Bool {
        get { shownRuntime.surfacesRenewalFailureAtOnce }
        set { shownRuntime.surfacesRenewalFailureAtOnce = newValue }
    }
    /// The device has a usable network path (the app's one path monitor).
    @Published var networkPathUsable = true
    var profiles: [String] {
        get { shownRuntime.profiles }
        set {
            shownRuntime.profiles = newValue
            // All's stores follow the profile order (the widget reads the first eight).
            guard actingOnRuntimeOnScreen else { return }
            syncInboxWidgetSources()
        }
    }
    /// The Chats list's All view, per dashboard (`AllProfilesChatsSettings`).
    var allProfilesChatsSettings: AllProfilesChatsSettings {
        get { shownRuntime.allProfilesChatsSettings }
        set { shownRuntime.allProfilesChatsSettings = newValue }
    }
    /// Every profile's chats for All, read in one request.
    var allProfilesCatalog: AllProfilesCatalog {
        get { shownRuntime.allProfilesCatalog }
        set { shownRuntime.allProfilesCatalog = newValue }
    }
    var allProfilesCatalogTask: Task<Void, Never>? {
        get { shownRuntime.allProfilesCatalogTask }
        set { shownRuntime.allProfilesCatalogTask = newValue }
    }
    /// Which read `allProfilesCatalogTask` is, so only it clears the handle.
    var allProfilesCatalogRead: UUID? {
        get { shownRuntime.allProfilesCatalogRead }
        set { shownRuntime.allProfilesCatalogRead = newValue }
    }
    @Published var sessionFilterOrder: [SessionSource] = AppState.defaultSessionFilterOrder

    /// The file readers handed out, one for each dashboard and profile
    /// (`gatewayMediaResolver(for:)`).
    var gatewayMediaResolvers: [GatewayMediaOwner: GatewayMediaDataURLResolver] = [:]
    /// See `roomFilePicturesResolver` (GroupRoomFiles.swift).
    var cachedRoomFilesResolver: GatewayMediaDataURLResolver? {
        get { shownRuntime.cachedRoomFilesResolver }
        set { shownRuntime.cachedRoomFilesResolver = newValue }
    }

    /// The open chat's pictures, which a tapped one pages through in the
    /// viewer: the saved copy's while it stands in for the chat. One
    /// instance, so the rows reading it never redraw for it; the list is
    /// read only when a picture is tapped.
    lazy var chatImageGallery = ImageGallerySource { [weak self] in
        guard let self else { return [] }
        return ChatImageGallery.items(in: self.chatRowsOnScreen, resolver: self.chatMediaResolver)
    }

    /// Another combined dashboard's file readers, by dashboard and profile
    /// (its Artifacts in All).
    var keptGatewayMediaResolvers: [String: GatewayMediaDataURLResolver] = [:]

    /// The profile the dashboard acted on is on: the one on screen's, or,
    /// while another dashboard's work runs in its scope (`act(onRuntime:)`),
    /// that dashboard's own (`DashboardRuntime.activeProfile`). What reacts
    /// to a change on screen runs only for the one on screen.
    var activeProfile: String {
        get { farBotScope?.focus.profile ?? shownRuntime.activeProfile }
        set {
            let oldValue = shownRuntime.activeProfile
            shownRuntime.activeProfile = newValue
            guard actingOnRuntimeOnScreen else { return }
            refreshActiveChatScrollSessionIdentity()
            if oldValue != activeProfile {
                // Its own saved voice jobs, if no boundary already took them.
                // Not while a live call keeps its profile (and so its jobs'
                // ledger) across the switch (all-live stage 2).
                if voiceJobLedgerRestoredKey != nil, voiceJobLedgerRestoredKey != voiceJobLedgerKey {
                    scheduleVoiceJobLedgerRestore()
                }
                composerNotice = nil
                botsListNotice = nil
                restoreDisplayPreferences()
                restoreBusyInputMode()
                dismissChatTakeover()
                agentSettings.leave(scope: agentSettingsScope)
                // Every profile's confirmations stay through a profile
                // switch (issue 4547); another dashboard's go.
                presentedScreens.leave(unlessFrom: presentedScreensDashboard)
                schedulePendingComposerSendCheck()
                Task { await syncPreferences() }
                updateChatOnScreen()
            }
        }
    }
    /// The saved dashboards on screen weren't written: the store refused the
    /// write while it couldn't set aside a record this build can't read
    /// (issue 4710). Saved Dashboards says so, and the next change or the
    /// next foreground writes them again.
    @Published var savedDashboardsUnsaved = false
    /// Removed dashboards whose copy set aside couldn't be taken out after
    /// the list without them was saved: the next foreground tries again,
    /// and Saved Dashboards says the list isn't saved until it lands.
    /// `aside`: the rows set aside it takes out, which the sweep for removed
    /// dashboards doesn't count as saved meanwhile.
    var pendingSetAsideForgets: [(id: UUID, normalizedURL: String, aside: Set<UUID>)] = []
    /// The saved multi-dashboard registry (#148). `activeDashboardID` is the
    /// dashboard the user last chose — set at switch intent, kept on failed
    /// switches, so a selected target never silently falls back to another
    /// server.
    @Published var savedDashboardRegistry: SavedDashboardRegistry {
        didSet {
            // Plain HTTP approved after the warning goes with the last saved
            // dashboard at its origin, removed or moved away (issue 4269).
            // Only origins a saved dashboard left: an approval made for a
            // sign-in still under way isn't saved anywhere yet.
            if oldValue.dashboards != savedDashboardRegistry.dashboards {
                PlainHTTPApprovals.shared.revokeOrigins(leftBy: oldValue.dashboards, keeping: savedDashboardRegistry.dashboards)
            }
            // The share sheet offers one's own Hermes only while there is one.
            if oldValue.dashboards.isEmpty != savedDashboardRegistry.dashboards.isEmpty { publishShareDraftSettings() }
            if oldValue.activeDashboardID != savedDashboardRegistry.activeDashboardID {
                clearNeedsYouWidget()
                // A switch makes the chat on screen this dashboard's until
                // it clears it, as before.
                farChat = nil
                composerNotice = nil
                botsListNotice = nil
                widgetSettledCatalogOwner = nil
                chatCategoryPrompt = nil
                let selectedDashboard = savedDashboardRegistry.activeDashboardID
                let selectedProfile = selectedDashboard.flatMap { rememberedActiveProfile(for: $0) } ?? "default"
                publishWidgetCurrentWorkspace(dashboardID: selectedDashboard, profile: selectedProfile)
                reloadDashboardScopedPresentation()
                schedulePendingComposerSendCheck()
                // The takeover belongs to the other host's chat.
                dismissChatTakeover()
                // Until the newly selected host answers, the manager it last
                // reported words the plugin asks, not the old host's.
                let askedBefore = PluginUpdateAsk.managedAsk
                PluginUpdateAsk.setActive(managedBy: NotifierPluginStatus.Remembered.managedBy(for: selectedDashboard, in: defaults))
                if PluginUpdateAsk.managedAsk != askedBefore { shareWatchCallVoices() }
            }
        }
    }
    @Published var defaultProfileName: String {
        didSet {
            persistSiriProfileNames()
            stampMainBotConduitName()
            syncInboxWidgetSources()
        }
    }
    /// Each profile's `display_name` set in Hermes, when it has one (#1046):
    /// "Coding Assistant" for `coding-agent`. Names only; routing keeps the
    /// profile id.
    var profileHermesNames: [String: String] {
        get { shownRuntime.profileHermesNames }
        set {
            shownRuntime.profileHermesNames = newValue
            guard actingOnRuntimeOnScreen else { return }
            persistSiriProfileNames()
            stampMainBotConduitName()
            syncInboxWidgetSources()
        }
    }
    /// Each profile's bot title (`ui_meta['hermes-bots'].title`), the name
    /// Edit Bot, the Profiles sheet and Hermes Desktop rename it with. It
    /// wins over `display_name`, as on Desktop and in the bot's pushes.
    var profileBotTitles: [String: String] {
        get { shownRuntime.profileBotTitles }
        set {
            shownRuntime.profileBotTitles = newValue
            guard actingOnRuntimeOnScreen else { return }
            persistSiriProfileNames()
            stampMainBotConduitName()
            syncInboxWidgetSources()
        }
    }
    @Published var profileAvatarURLs: [String: URL] {
        // Also bumped when a photo's bytes change under the same URL, so the
        // glow colors drawn from the photos are worked out again.
        didSet { profileAvatarRevision &+= 1 }
    }
    /// Backdrop glow colors picked in the profile picker (`#rrggbb`), for
    /// the selected dashboard.
    var profileGlowPicks: [String: String] {
        get { shownRuntime.profileGlowPicks }
        set { shownRuntime.profileGlowPicks = newValue }
    }
    /// Names given in the profile picker to profiles a gateway without bot
    /// looks can't name, for the selected dashboard.
    var profileDeviceNames: [String: String] {
        get { shownRuntime.profileDeviceNames }
        set {
            shownRuntime.profileDeviceNames = newValue
            guard actingOnRuntimeOnScreen else { return }
            persistSiriProfileNames()
            syncInboxWidgetSources()
        }
    }
    var profileAvatarRevision: Int {
        get { shownRuntime.profileAvatarRevision }
        set { shownRuntime.profileAvatarRevision = newValue }
    }
    var profileGlowCache: (key: ProfileGlowCacheKey, colors: [String: ProfileGlowRGB])? {
        get { shownRuntime.profileGlowCache }
        set { shownRuntime.profileGlowCache = newValue }
    }
    /// Each photo's colors, kept while the photos stay the same, so a pick
    /// (a color drag sets one per tick) never samples the photos again.
    var profileGlowPalettes: (avatarRevision: Int, byURL: [URL: [ProfileGlowRGB]]) {
        get { shownRuntime.profileGlowPalettes }
        set { shownRuntime.profileGlowPalettes = newValue }
    }
    @Published var isProfileSwitching = false
    /// How long a profile switch's follow-up reads wait after it ends: the
    /// profile strip's slide-in (`ConduitMotion.easeSpring`, response
    /// 0.5 s), which each publish they make would cost frames. Tests
    /// shorten it.
    var profileSwitchFollowUpDelay: Duration = .milliseconds(500)
    /// The slide-in after the last switch ended, and the follow-ups waiting
    /// for the running one to end (`waitOutProfileSwitchSlideIn`).
    var profileSwitchSlideIn: Task<Void, Never>?
    var profileSwitchEndWaiters: [CheckedContinuation<Void, Never>] = []
    @Published var appIconChoice: AppIconChoice
    var dashboardTicketBridge: DashboardTicketBridge? {
        get { shownRuntime.dashboardTicketBridge }
        set {
            shownRuntime.dashboardTicketBridge = newValue
            if newValue != nil { watchMemoryOutbox.flush() }
            // A new sign-in: the next forced one asks this bridge.
            if newValue != nil, let dashboardID = activeDashboardID { forcedSignInWasNative[dashboardID] = nil }
            // Signed out: dictation words stop going to that Hermes.
            if newValue == nil { DictationVocabularyStore.shared.disconnect() }
        }
    }
    /// Combined dashboards left while connected, each still holding its
    /// socket and bridge so a switch back takes it up at once
    /// (AppState+CombinedDashboards.swift).
    @Published var keptDashboardRuntimes: [UUID: KeptDashboardRuntime] = [:]
    /// Combined dashboards signing in quietly beside the one on screen
    /// (stage 3b), and the count that fences one whose kept set was let go
    /// meanwhile (Conduit left the screen).
    /// Published: the Saved Dashboards row and the dashboard menu say
    /// Connecting… while one is under way (stage 3c).
    @Published var combinedSignInsUnderWay: Set<UUID> = []
    /// Why a combined dashboard beside the one on screen isn't connected:
    /// its last quiet sign-in failed, or it has nothing to sign in with
    /// quietly. Gone once it connects, is on screen, or leaves the group.
    @Published var combinedDashboardTrouble: [UUID: CombinedDashboardTrouble] = [:]
    /// Each combined dashboard that's down: how many retries it has had in
    /// a row, and the one waiting.
    /// Published because `chatIsRecoveringConnection` reads it between early retries.
    @Published var combinedDashboardRetries: [UUID: CombinedDashboardRetry] = [:]
    /// Combined dashboards whose quiet sign-in was refused (the password or
    /// the grant turned down): no pass asks again until it's opened.
    var combinedSignInsRefused: Set<UUID> = []
    /// The combined dashboard on screen that couldn't be reached (issue
    /// 3898): while it stays down, the group's others sign in beside it
    /// anyway, and the first that connects opens in its place.
    var combinedScreenUnreachable: UUID?
    /// The first retry's wait; each one after doubles it, up to
    /// `combinedDashboardRetryMaxDelay`. Shorter in tests.
    var combinedDashboardRetryBaseDelay: TimeInterval = 30
    /// Quiet sign-ins still out whose dashboard was signed out of or moved
    /// since: what they finish is dropped, whatever it signed in with. (A
    /// later pass finds nothing to sign in with: Sign Out clears the
    /// session, the grant and the password.)
    var combinedSignInsCalledOff: Set<UUID> = []
    /// The bridge each quiet sign-in still out signs in with, so calling it
    /// off stops a grant refresh it has under way from saving the grant
    /// again after a sign-out cleared it.
    var combinedSignInBridges: [UUID: DashboardTicketBridge] = [:]
    var keptDashboardRuntimesGeneration: UInt64 = 0
    /// Call-ended releases for a Bot Chat's hold that couldn't reach their
    /// dashboard as it was left (sign-out, switch): sent when that dashboard
    /// connects again, so the plugin drops its coordinator updates before
    /// the two-hour expiry (#5060's leftovers).
    var pendingVoiceCallLefts: [PendingVoiceCallLeft] = []
    /// Releases whose send, retry included, hasn't ended: such a release is
    /// in neither the queue nor landed yet.
    var voiceCallLeftsSending = 0
    /// Each kept dashboard's profiles, read through its kept bridge (stage
    /// 4a's Needs you reads every one of them), with the bridge they were
    /// read through and when: a new kept connection reads them again, and
    /// so does a pass past `keptDashboardProfilesMaxAge`.
    var keptDashboardProfiles: [UUID: (bridge: ObjectIdentifier, profiles: [String], at: Date)] = [:]
    /// The dashboard whose connection's sync has settled (its chat list and
    /// bots in), before the reads that follow it: another combined
    /// dashboard's bot opens from here rather than after them. Cleared as
    /// a switch starts.
    var chatSyncSettledDashboardID: UUID?
    /// Each other combined dashboard's newest chats (all-live stage 4b),
    /// read through its kept connection for the profile it last used.
    @Published var combinedDashboardChats: [UUID: CombinedDashboardChats] = [:]
    /// Each other combined dashboard's bots (all-live stage 4c), read
    /// through its kept client.
    @Published var combinedDashboardBots: [UUID: CombinedDashboardBots] = [:]
    /// Each other combined dashboard's group chats (the rooms its Hermes
    /// hosts and its copies), read through its kept connection.
    @Published var combinedDashboardRooms: [UUID: CombinedDashboardRooms] = [:]
    /// Whether each other combined dashboard's Hermes hosts group chats: its
    /// kept room read answered `groups.list` (true), said it has no such
    /// method (false, an older Hermes), or hasn't answered yet (absent). Its
    /// bot's menu offers New Group Chat with… only where it's true.
    var combinedDashboardGroupsAvailable: [UUID: Bool] = [:]
    /// Another combined dashboard's bots' work, as their pills show it on
    /// Bots Home: read through its kept connection, by bot (Eric,
    /// 2026-11-16: the far bots showed no "Needs you" or work status).
    @Published var combinedDashboardBotWork: [UUID: [String: BotWorkSnapshot]] = [:]
    /// What another combined dashboard's plugin serves, read through its
    /// kept connection (keyed by that connection's bridge).
    var combinedDashboardPluginCapabilities: [UUID: KeptPluginReport] = [:]
    /// Each other combined dashboard's Conduit plugin on Settings > Conduit
    /// plugin: what it last reported and its update run
    /// (AppState+OtherDashboardsPlugin.swift).
    @Published var otherDashboardPlugins: [UUID: OtherDashboardPlugin] = [:]
    /// Each other dashboard's running plugin update, and its watchdog.
    var otherDashboardPluginTasks: [UUID: Task<Void, Never>] = [:]
    var otherDashboardPluginWatchdogs: [UUID: Task<Void, Never>] = [:]
    /// The kept connection whose plugin the Needs you pass last asked for
    /// its Hermes' name, by dashboard: asked once per connection, so an old
    /// plugin without the route isn't asked on every poll (Dashboard names).
    /// One that didn't answer is asked again from `retryAt` (issue 2948).
    var combinedDashboardNameReads: [UUID: (bridge: ObjectIdentifier, retryAt: Date?)] = [:]
    /// When the Needs you poll last read another combined dashboard's
    /// waits, by dashboard and profile, with the kept connection it read
    /// through: a poll pass reads them at most every
    /// `combinedDashboardWaitsMaxAge` (issue 3282).
    var combinedDashboardWaitsReadAt: [String: (bridge: ObjectIdentifier, at: Date)] = [:]
    /// A push, the open list or an action asked for the other combined
    /// dashboards' waits while a pass ran: the next pass reads them all.
    var combinedDashboardWaitsForced = false
    /// Whether the last forced sign-in of each dashboard was a native one,
    /// decided while its bridge was still there: a repeat finds the bridge
    /// gone and, after a silent renewal, the native grant cleared too.
    var forcedSignInWasNative: [UUID: Bool] = [:]
    /// Tests answer the Desktop group projection's read and write
    /// (removeDesktopGroupChat); nil goes through the client.
    var desktopGroupProjectionForTesting: DesktopGroupProjectionAccess?
    /// Test seam: a bot category write (AppState+BotCategories), by
    /// profile name.
    var botCategoryWriterForTesting: ((String, BotCategoryTag?) async -> Bool)?
    /// Bots Home's one order for a combined group's bots, mixed across the
    /// dashboards as the user arranged them (Eric, 2026-11-16), kept on
    /// this phone (CombinedBotsHomeOrder).
    @Published var combinedBotsHomeOrder: [String] = []
    /// The last combined Bots Home grid and the evidence it was built from,
    /// with what each was read from: every Bots and Chats view reads them
    /// several times a redraw, hidden tabs' included (CombinedBotsMemo).
    var combinedBotsMemo = CombinedBotsMemo()
    /// How long a sync's older pages wait before their failed read goes
    /// again (loadDeferredCatalogPages). Test seam.
    var deferredCatalogRetryDelay: Duration = .seconds(2)
    /// Each other combined dashboard's count of new Pulse cards (all-live
    /// stage 4d), read through its kept connection.
    @Published var combinedDashboardPulse: [UUID: CombinedDashboardPulse] = [:]
    /// Another combined dashboard's profile picked on Chats' strip: All
    /// narrowed to its chats, in place, with no switch
    /// (`chatsFarProfileInEffect`).
    @Published var chatsFarProfile: ChatsFarProfileFocus?
    /// Another dashboard's profile the Tasks tab shows in place (its chip on
    /// Tasks' strip), read and acted on through its kept connection with no
    /// switch (AppState+CombinedTasks.swift). Nil for the one on screen's.
    @Published var tasksFarProfile: ChatsFarProfileFocus?
    /// The bot state that profile's Tasks read and act on, with its runtime.
    var farTasksScope: FarBotScope?
    var farTasksBotChanges: AnyCancellable?
    /// The other combined dashboard whose Pulse the page shows (its chip),
    /// nil for the one on screen's (`pulseDashboardID`).
    @Published var pulseShownDashboardID: UUID? {
        // The page draws that dashboard's runtime, so its changes redraw it.
        didSet { if oldValue != pulseShownDashboardID { republishRuntime(pulseRuntime, for: "pulse") } }
    }
    /// Reads a kept dashboard's bot roster through its client. Tests set it.
    var keptDashboardBotRosterReader: ((HermesClient) async throws -> BotRosterSnapshot)?
    /// Tests' stand-in for the route read after a fallback
    /// (`refreshRouteAfterFallback`); nil reads `session.info`.
    var chatRouteRead: ((HermesClient, String, String?) async throws -> SessionRuntimeSnapshot?)?
    /// Reads the rooms a kept dashboard's Hermes hosts through its client.
    /// Tests set it.
    var keptDashboardRoomsReader: ((HermesClient) async throws -> [GroupRoom])?
    /// Reads a kept dashboard's JSON route through its bridge. Tests set it.
    var keptDashboardJSONReader: ((DashboardTicketBridge, String) async throws -> [String: Any])?
    /// Lets the kept connections go once Conduit has been off screen for
    /// the background grace.
    var keptDashboardRuntimesGraceTask: Task<Void, Never>?
    /// A kept dashboard's chats read due after its `sessions.changed` (one
    /// read per wait, at most), by dashboard, and the wait (a test sets none).
    var keptDashboardChatsChangeReads: [UUID: Task<Void, Never>] = [:]
    var keptDashboardChatsChangeWait: Duration = .seconds(2)
    var voiceAssistantObservers: [UUID: @MainActor (VoiceAssistantEvent) -> Void] = [:]
    /// The turn Voice cancelled, by its execution generation (see
    /// `takeVoiceEventAfterCancel`).
    var voiceCancelledTurns: [String: Int] = [:]
    /// Which write made each chat's note, so a failed cancel takes back
    /// only its own (`restoreVoiceCancelNote`).
    var voiceCancelNoteWrites: [String: Int] = [:]
    var lastVoiceCancelNoteWrite = 0
    /// The execution generation the stream event being handled names.
    var handledStreamEventGeneration: Int?
    /// Tests stand in for the client's `runningTurnGeneration(for:)`.
    var runningTurnGenerationLookup: ((String) -> Int?)?

    // MARK: - Session (AppState+Session.swift)

    var sessions: [SessionSummary] {
        get { shownRuntime.sessions }
        set {
            shownRuntime.sessions = newValue
            guard actingOnRuntimeOnScreen else {
                if farChat?.dashboardID == activeDashboardID { openChatPinnedRepliesCache = nil }
                return
            }
            sessionsRevision &+= 1
            catalogRowsByAnyID = nil
            refreshActiveChatScrollSessionIdentity()
            observeChatReadState()
            updateSessionReferenceTitles()
            noteRowOfChatOnScreenOnceListed()
        }
    }
    /// Catalog owner captured only after its asynchronous load is admitted.
    /// Widget projection checks this before pairing rows with the selected ID.
    var widgetSettledCatalogOwner: WidgetWorkspaceID?
    var widgetSnapshotPublicationSuppressionDepth = 0
    var widgetSnapshotStoreOverride: WidgetSnapshotStore?
    var widgetSnapshotReloadOverride: (() -> Void)?
    var widgetReloadDebouncer: WidgetReloadDebouncer?
    @Published var livePagesWidgetLink: LivePagesWidgetLink?
    var livePagesWidgetInstalled = false
    var livePagesReads = LivePagesWidgetReads()
    /// The Live Pages widget's file, whether it's installed and the stores'
    /// reads, for tests (AppState+LivePagesWidget). `.some(nil)` is a phone
    /// with no App Group container.
    var livePagesWidgetURLOverride: URL??
    var livePagesWidgetInstalledOverride: Bool?
    var pagesClientOverride: ((PageSource) -> PagesClient)?
    /// The Pulse widget's file and reload, for tests (AppState+PulseWidget).
    var pulseWidgetStoreOverride: PulseWidgetStore?
    var pulseWidgetReloadOverride: (() -> Void)?
    /// The open cards the Pulse widget last had reloaded for, by id and
    /// when each came: a feed read that changes them reloads it.
    var pulseWidgetCardsSeen: [Int: Double]?
    /// The cards a Pulse widget Do it is sending now, by dashboard, so a second press sends nothing.
    var pulseWidgetDoItsRunning: Set<PulseWidgetLink> = []
    // MARK: Shared drafts (AppState+ShareDraft.swift)
    /// Test seam: the share inbox in place of the App Group's.
    var shareDraftInboxOverride: ShareDraftInbox?
    /// Test seam: where the composer's limit is published for the share sheet.
    var shareDraftSettingsDefaultsOverride: UserDefaults?
    /// Test seam: sends a Sort it out or Remember it share in place of
    /// submitComposer.
    var sharedDraftSendOverride: ((String, [Attachment]) async -> Bool)?
    /// The shared draft whose chat is opening.
    var sharedDraftLaunch: SharedDraftLaunch?
    /// A shared draft is being put in the composer.
    var isDeliveringSharedDraft = false
    /// The launch that just ended was a shared draft's, which says what
    /// happened itself: the widget's words don't apply.
    var sharedDraftLaunchOwnsFinish = false
    /// A shared draft with no dashboard of its own, waiting for the user to
    /// pick one.
    @Published var sharedDraftChoice: SharedDraftChoice?
    /// Drafts the user put off choosing a dashboard for: not asked about
    /// again until Conduit next comes to the front.
    var postponedSharedDraftIDs: Set<UUID> = []
    /// A draft for a shared bot is on its way into its chat (AppState+GuestShareDraft).
    var isOpeningGuestDraft = false
    /// This run, for the mark a shared draft carries while it opens: a mark
    /// from another run means that run stopped before the draft reached the
    /// composer (issue 4482).
    let sharedDraftRunID = UUID()
    // MARK: New chat links (AppState+NewChatLink.swift)
    /// A `conduit://new` link's launch, and what it carries (issue 3389).
    var newChatLinkLaunch: NewChatLinkLaunch?
    /// A link's text waiting for the user's Send (`send=1`).
    @Published var newChatLinkConfirmation: NewChatLinkConfirmation?
    /// Test seam: sends a link's text in place of submitComposer.
    var newChatLinkSendOverride: ((String) async -> Bool)?
    /// Test seam: names the new chat in place of renameSession.
    var newChatLinkTitleOverride: ((String) async -> Void)?
    var widgetAwaitingInteractiveAuthenticationDashboardID: UUID?
    /// Refresh tokens a sign-out handed to Hermes' logout, until revoked.
    var serverSignOutQueue: ServerSignOutQueue = .shared
    /// Client certificates (mTLS); tests give their own.
    var clientCertificateStore: ClientCertificateStore = .shared
    lazy var widgetLaunchCoordinator: WidgetLaunchCoordinator = {
        let clock = ContinuousClock()
        let origin = clock.now
        return WidgetLaunchCoordinator(
            now: { origin.duration(to: clock.now) },
            prepare: { [weak self] link, lease in
                guard let self else { return .failed(AppLocalization.string("WidgetLaunch.WorkspaceUnavailable")) }
                return await self.prepareWidgetLaunch(link, lease: lease)
            },
            perform: { [weak self] link, lease in
                guard let self else { return .failed(AppLocalization.string("WidgetLaunch.WorkspaceUnavailable")) }
                return await self.performWidgetLaunch(link, lease: lease)
            },
            finish: { [weak self] outcome in
                guard let self else { return }
                if self.sharedDraftLaunchOwnsFinish {
                    self.sharedDraftLaunchOwnsFinish = false
                    self.newChatLaunchOrigin = .widget
                    if case .failed = outcome { self.widgetAwaitingInteractiveAuthenticationDashboardID = nil }
                    return
                }
                let origin = self.newChatLaunchOrigin
                self.newChatLaunchOrigin = .widget
                if outcome == .handled {
                    switch origin {
                    case .app: self.focusNewChatComposer()
                    // Asked for to type (the Action Button, issue 2860):
                    // the keyboard comes up on a phone too.
                    case .shortcut: self.focusNewChatComposer(onEveryDevice: true)
                    // Asked for to talk (issue 3826): it records at once.
                    case .voiceMessage: self.startVoiceMessageInNewChat(recorder: self.voiceMessageLaunchRecorder ?? .shared)
                    case .widget: break
                    }
                }
                guard case .failed(let widgetMessage) = outcome else { return }
                self.widgetAwaitingInteractiveAuthenticationDashboardID = nil
                // The widget's words send someone back to the widget, which
                // the app's New Chat and the shortcut don't have.
                let message: String
                switch origin {
                case .widget:
                    message = widgetMessage
                case .shortcut where self.isVoiceCallInProgress, .voiceMessage where self.isVoiceCallInProgress:
                    message = AppLocalization.string("End the call to start a new chat.")
                case .app, .shortcut, .voiceMessage:
                    message = AppLocalization.string("Couldn't start a new chat. Check your connection and try again.")
                }
                self.errorMessage = message
                // The composer shows errorMessage only while it's locked,
                // and the V2 lists or a call's screen cover it, so a notice
                // says it too, or the tap looks ignored (a call stops a
                // launch for another workspace). Only V2 draws the notice.
                if V2ShellPreference.isOn { self.showNotice(message, systemImage: "exclamationmark.circle") }
            },
            pendingLinkChanged: { [weak self] link in
                self?.widgetLaunchPendingLinkChanged(link)
            },
            ended: { [weak self] link, outcome in
                self?.sharedDraftLaunchEnded(link, outcome: outcome)
                self?.newChatLinkLaunchEnded(link, outcome: outcome)
            }
        )
    }()
    /// What sent the pending launch: a widget (or a shared draft), the
    /// app's own New Chat, or the New Chat shortcut.
    var newChatLaunchOrigin: NewChatLaunchOrigin = .widget
    /// A Mac has a keyboard at hand, so the app's own New Chat opens ready
    /// to type. Tests stand in for a Mac.
    var newChatFocusesComposer = ProcessInfo.processInfo.isiOSAppOnMac
    var widgetSessionMutationRequestOverride: ((String, String, [String: Any]?) async throws -> [String: Any])?
    /// "host|profile" whose Hermes answered 404 for the mutation snapshot
    /// (older than the route): its writes skip the read until a write is
    /// refused for missing identity, which clears the mark.
    var hostsWithoutMutationSnapshot: Set<String> {
        get { shownRuntime.hostsWithoutMutationSnapshot }
        set { shownRuntime.hostsWithoutMutationSnapshot = newValue }
    }
    /// Tests and the UI fixture: stands in for Hermes creating a chat, for
    /// a widget's New Chat and the app's own alike.
    var widgetSessionCreatorOverride: (@MainActor (HermesClient, String?) async throws -> (sessionId: String, storedSessionId: String?, profile: String?))?
    /// Tests: the recorder a Voice Message launch's new chat records with,
    /// so a launch test never reaches the microphone.
    var voiceMessageLaunchRecorder: VoiceMessageRecorder?
    @Published var cronSessions: [SessionSummary] = [] {
        didSet {
            cronSessionsRevision &+= 1
            refreshActiveChatScrollSessionIdentity()
            // Pinned runs carry read state too (#485).
            observeChatReadState()
            updateSessionReferenceTitles()
            noteRowOfChatOnScreenOnceListed()
        }
    }
    /// The catalog's rows under every id they answer to, built once per
    /// `sessions` change for `catalogRow(answeringTo:)`.
    var catalogRowsByAnyID: [String: SessionSummary]?
    /// The client whose gateway rejected `session.workspace.move` as an
    /// unknown method. Scoped to that client so any new connection (a
    /// reconnect, or a gateway upgraded in place) probes the RPC again.
    weak var workspaceMoveUnsupportedClient: HermesClient? {
        willSet { objectWillChange.send() }
    }

    /// The client whose gateway rejected `projects.update` or
    /// `projects.delete`; project rename and delete stop being offered for
    /// it while the project list itself stays.
    weak var projectEditingUnsupportedClient: HermesClient? {
        willSet { objectWillChange.send() }
    }
    /// The bot on screen's projects, and whether its Hermes has them
    /// (`BotState`).
    var projects: [ProjectSummary] {
        get { shownBot.projects }
        set { shownBot.projects = newValue }
    }
    var projectsSeededFromSavedList: Bool {
        get { shownBot.projectsSeededFromSavedList }
        set { shownBot.projectsSeededFromSavedList = newValue }
    }
    var supportsProjects: Bool {
        get { shownBot.supportsProjects }
        set { shownBot.supportsProjects = newValue }
    }
    var projectsLoading: Bool {
        get { shownBot.projectsLoading }
        set { shownBot.projectsLoading = newValue }
    }
    var projectsLoadFailed: Bool {
        get { shownBot.projectsLoadFailed }
        set { shownBot.projectsLoadFailed = newValue }
    }
    var projectsLastReadFailed: Bool {
        get { shownBot.projectsLastReadFailed }
        set { shownBot.projectsLastReadFailed = newValue }
    }
    @Published var archivedSessions: [SessionSummary] = []
    @Published var pinnedSessionIDs: [String] = []
    /// Starred chats, per profile, kept per dashboard and shared through the host's chat-sync route (#757, #5046).
    @Published var sessionStars = SessionStars()
    /// Done chats, per profile, as the plugin keeps them (ChatDoneMarks).
    @Published var chatDoneMarks = ChatDoneMarks()
    /// When each dashboard and profile's Done marks were last read, the
    /// reads on their way, the writes not answered yet and a count each
    /// write moves, so a read from before one is dropped (AppState+ChatDone,
    /// keyed by chatDoneMarksKey).
    var chatDoneMarksReadAt: [String: Date] = [:]
    var chatDoneMarksReads: Set<String> = []
    var chatDoneMarksPendingWrites: [String: Int] = [:]
    var chatDoneMarksWrites: [String: Int] = [:]
    var chatDoneMarksWriteTail: [String: Task<Void, Never>] = [:]
    var chatDoneMarksReadFailureLogged: Set<String> = []
    /// Muted chats, per profile, as the plugin keeps them (ChatMutes), and
    /// their reads and writes' bookkeeping (AppState+ChatMute, keyed by
    /// chatDoneMarksKey). Each write moves `chatMutesWrites`, so a read from
    /// before it is dropped.
    @Published var chatMutes = ChatMutes() {
        // A timed mute that ends takes its bell and menu with it then.
        didSet { scheduleChatMuteEnd() }
    }
    var chatMutesEnd: (at: Date, task: Task<Void, Never>)?
    var chatMutesReadFailureLogged: Set<String> = []
    var chatMutesReadAt: [String: Date] = [:]
    var chatMutesReads: Set<String> = []
    var chatMutesPendingWrites: [String: Int] = [:]
    var chatMutesWrites: [String: Int] = [:]
    var chatMutesWriteTail: [String: Task<Void, Never>] = [:]
    /// The other combined dashboards' Done marks and mutes, each as its own
    /// plugin keeps them (AppState+FarChatMarks.swift): their chats show
    /// and change them without a switch.
    @Published var farChatDoneMarks: [UUID: ChatDoneMarks] = [:]
    @Published var farChatMutes: [UUID: ChatMutes] = [:]
    /// The other combined dashboards' stars, read from this phone's copy
    /// under each dashboard as a row first asks, and read anew after a
    /// switch (`farSessionStars`).
    var farSessionStarsByDashboard: [UUID: SessionStars] = [:]
    /// The last read-flag write under way for each other combined
    /// dashboard: the next one waits for it (`setFarSessionsUnread`).
    var farReadFlagWriteTail: [UUID: Task<Void, Never>] = [:]
    /// Each far row's read-flag changes still on their way, by dashboard,
    /// profile and chat (`setFarSessionsUnread`).
    var farReadFlagChanges: [String: FarReadFlagChange] = [:]
    /// The Pinned section's order, per profile (issue 1354).
    @Published var pinnedChatOrder = PinnedChatOrder()
    /// All's combined Pinned section order across combined dashboards (desktop#1427), kept on this device.
    @Published var combinedPinnedChatOrder: [String] = []
    /// Each other combined dashboard's per-profile Pinned chat orders (desktop#1427), loaded from UserDefaults and synced prefs.
    @Published var farPinnedChatOrders: [UUID: PinnedChatOrder] = [:]
    /// Each far row's pin changes still on their way, by dashboard, profile
    /// and pin id (`toggleFarSessionPinned`).
    var farPinWriteChanges: [String: FarPinWriteChange] = [:]
    /// Which `(dashboardID, profile)` synced pinned orders were already read on each kept bridge.
    var farPinnedOrderReadBridges: [String: ObjectIdentifier] = [:]
    /// Which `(dashboardID, profile)` synced pinned order reads are currently in flight.
    var farPinnedOrderReadInFlight: Set<String> = []
    /// Per `(dashboardID, profile)` local edit revision so an older GET cannot overwrite a newer drag.
    var farPinnedOrderRevisions: [String: UInt64] = [:]
    /// Per `(dashboardID, profile)` orders a far host hasn't acknowledged, retried on its next refresh (desktop#1427).
    var farPinnedOrderUploads: [String: FarPinnedOrderUpload] = [:]
    /// Per `(dashboardID, profile)` the last order upload queued, so they reach that host in order (desktop#1427 review).
    var farPinnedOrderUploadTail: [String: Task<Bool, Never>] = [:]
    /// Each dashboard's upload lifecycle, bumped when its lists are forgotten so
    /// uploads queued before can't send through a replacement connection (desktop#1427 review).
    var farPinnedOrderLifecycle: [UUID: UInt64] = [:]
    /// The bots' order on Bots Home and every bot list (AppState+BotOrder).
    @Published var botOrder = BotOrder()
    /// Bots Home's categories' order, by name (BotCategories), per
    /// dashboard, synced as `bots.categories`.
    @Published var botCategoryOrder = BotOrder()
    /// Group chats filed under a category, room id to name (BotCategories).
    @Published var groupRoomCategories: [String: String] = [:]
    /// Chats filed under a category, across profiles, and the headings'
    /// order (ChatCategories, issue 3658), per dashboard, synced as
    /// `chats.categories`.
    @Published var chatCategories = ChatCategories()
    /// Each other combined dashboard's chat categories, as saved on this
    /// phone for it (issue 3899): a cache of its saved copy, filled as
    /// it's read and published through `objectWillChange` when it changes.
    var farChatCategoryCache: [UUID: ChatCategories] = [:]
    /// Which kept bridge each far dashboard's synced categories were read on.
    var farChatCategoriesReadBridges: [UUID: ObjectIdentifier] = [:]
    /// Per far dashboard, bumped by each change made here, so a read sent
    /// before it can't take its place.
    var farChatCategoriesRevisions: [UUID: UInt64] = [:]
    /// Per far dashboard, the last send queued, so they reach its host in order.
    var farChatCategoriesUploadTail: [UUID: Task<Bool, Never>] = [:]
    /// How the Projects list is ordered, Recent, Name or Custom
    /// (ProjectOrder), per dashboard, synced as `projects.order`.
    @Published var projectOrder = ProjectOrder()
    /// New Category…, Rename… or Delete Category for the Chats list's
    /// categories, asked from RootView.
    @Published var chatCategoryPrompt: ChatCategoryPrompt?
    /// The group chats' order on Bots Home and every list of rooms, by room
    /// id (AppState+BotOrder).
    @Published var groupRoomOrder = BotOrder.rooms
    /// Group Settings asked for from a room's tile on Bots Home: the room
    /// opens, then its screen shows the settings once Hermes has read them.
    @Published var groupSettingsOnOpen: GroupSettingsRequest?
    /// Which Bot Chat grows out of its Bots Home portrait (BotZoomArm).
    var botZoom = BotZoomArm()
    /// Replies pinned to the top of their chat, per dashboard and profile
    /// (#918): two combined dashboards can each have a profile of the same
    /// name. Kept on this device only (AppState+PinnedReplies).
    @Published var pinnedRepliesByDashboard: [String: [String: [PinnedReply]]] = [:]
    /// A pinned reply the overview asked to show; the chat scrolls to it
    /// once its transcript has the row (AppState+PinnedReplies).
    @Published var pendingPinnedReplyReveal: PinnedReplyReveal?
    var openChatPinnedRepliesCache: (
        key: OpenChatPinnedRepliesKey,
        value: (pins: [PinnedReply], messageIDs: Set<String>)
    )?
    /// A pin change that stayed on this phone because Hermes didn't take
    /// it, shown for a moment with Hermes' reason (#555).
    @Published var pinSyncNotice: PinSyncNotice?
    /// The refusal `showCallRefusal` left on the drawer shell's error line (V2 off).
    var callRefusalOnErrorLine: String?
    /// What the user has and hasn't seen, per conversation (#454).
    var chatReadState: ChatReadState {
        get { shownRuntime.chatReadState }
        set { shownRuntime.chatReadState = newValue }
    }
    /// The dashboard whose saved ledger the screen's read state is: the one
    /// `loadChatReadState` last loaded (nil, a server outside the saved
    /// ones). While a switch clears the outgoing dashboard's rows it stays
    /// that one's, whatever the registry has selected (issue 3768).
    var chatReadStateDashboardID: UUID?
    /// Set while a dashboard switch retires the outgoing one's rows and open
    /// chat (`runDashboardSwitch`): they are still the screen's, so their
    /// last read bookkeeping writes its ledger, and the target's loads once
    /// they're cleared.
    var readStateWaitsForOutgoingRows = false
    /// The latest `session.active_list` snapshot and the profile it belongs
    /// to (#454).
    var liveSessionStatusIndex: SessionLiveStatusIndex {
        get { shownRuntime.liveSessionStatusIndex }
        set { shownRuntime.liveSessionStatusIndex = newValue }
    }
    /// Where active_list snapshots and a required sign-in reach the Lock
    /// Screen's turn activities (LiveTurnActivities); tests watch them. A
    /// snapshot answers true when a turn's chat was just seen absent and
    /// another read is needed to settle it.
    var liveTurnActivitiesRegistrySnapshot: @MainActor (Set<String>, String, String?) -> Bool = { ids, profile, dashboardID in
        LiveTurnActivities.shared?.reconcile(liveSessionIDs: ids, profile: profile, dashboardID: dashboardID) ?? false
    }
    /// Another combined dashboard's registry snapshot, read through its
    /// kept connection: it settles only the cards that name that dashboard.
    var farLiveTurnActivitiesRegistrySnapshot: @MainActor (Set<String>, String, String) -> Bool = { ids, profile, dashboardID in
        LiveTurnActivities.shared?.reconcile(liveSessionIDs: ids, profile: profile, dashboardID: dashboardID, namedOnly: true) ?? false
    }
    /// The one `session.active_list` read that settles a turn whose chat
    /// was just seen absent, whether or not the chat list (and its poll) is
    /// on screen.
    var liveTurnRegistryRecheck: Task<Void, Never>? {
        get { shownRuntime.liveTurnRegistryRecheck }
        set { shownRuntime.liveTurnRegistryRecheck = newValue }
    }
    /// Ends a dashboard's turn activities (Disconnect, Sign Out, a required
    /// sign-in), or with `true` only those the relay can't end by push.
    var liveTurnActivitiesEndDashboard: @MainActor (String?, Bool) -> Void = { dashboardID, keepingThoseOnRelay in
        LiveTurnActivities.shared?.endTurns(ofDashboard: dashboardID, keepingThoseOnRelay: keepingThoseOnRelay)
    }

    var liveSessionStatusProfile: String? {
        get { shownRuntime.liveSessionStatusProfile }
        set { shownRuntime.liveSessionStatusProfile = newValue }
    }
    /// The registries of the other profiles something on screen shows (All,
    /// a project's page, Bots Home), read by name beside the profile in
    /// use's.
    @Published var otherProfilesLiveStatus = OtherProfilesLiveStatus()
    /// Each bot's running chats' steps by session id, as the plugin notes
    /// them (BotLiveStep), read with Bots Home's registry reads.
    @Published var botLiveSteps: [String: [String: BotLiveStep]] = [:]
    /// Each other combined dashboard's registries, read by profile through
    /// its kept connection for its rows' status (AppState+FarLiveStatus).
    @Published var farLiveStatus: [UUID: FarLiveStatus] = [:]
    var farLiveStatusReading = false
    /// What on screen shows other profiles' live status, by what asked:
    /// their registries are read with the profile in use's while it shows.
    var liveStatusAsks: [String: LiveStatusAsk] = [:]
    /// The profiles whose live status read failure was logged, once per
    /// profile for the connection it names (another connection starts over).
    weak var liveStatusReadFailureClient: HermesClient?
    var liveStatusReadFailuresLogged: Set<String> = []
    /// The client whose gateway rejected `session.active_list`, so the chat
    /// list's poll stops asking it.
    weak var activeListUnsupportedClient: HermesClient?
    /// False once the gateway turned `session.active_list` down, so the chat
    /// list hides the Working and Needs input chips instead of showing a 0 it
    /// can't know. A successful poll turns it back on.
    var liveSessionStatusAvailable: Bool {
        get { shownRuntime.liveSessionStatusAvailable }
        set { shownRuntime.liveSessionStatusAvailable = newValue }
    }
    /// The client whose failed poll was already logged, so a flaky
    /// connection leaves one line rather than one per tick.
    weak var activeListFailureLoggedClient: HermesClient?
    /// The host the Desktop views below came from, when each profile was
    /// last asked, and the newest settled time it reported.
    var desktopViewsHost: String? {
        get { shownRuntime.desktopViewsHost }
        set { shownRuntime.desktopViewsHost = newValue }
    }
    var desktopViewsFailureLogged: Bool {
        get { shownRuntime.desktopViewsFailureLogged }
        set { shownRuntime.desktopViewsFailureLogged = newValue }
    }
    var desktopViewsFetchedAt: [String: Date] {
        get { shownRuntime.desktopViewsFetchedAt }
        set { shownRuntime.desktopViewsFetchedAt = newValue }
    }
    var lastVisibleAskedAt: [String: Date] {
        get { shownRuntime.lastVisibleAskedAt }
        set { shownRuntime.lastVisibleAskedAt = newValue }
    }
    var lastVisibleFailureLogged: Bool {
        get { shownRuntime.lastVisibleFailureLogged }
        set { shownRuntime.lastVisibleFailureLogged = newValue }
    }
    var lastVisibleRecheck: Task<Void, Never>? {
        get { shownRuntime.lastVisibleRecheck }
        set { shownRuntime.lastVisibleRecheck = newValue }
    }
    var chatLatestPreviews: ChatLatestPreviews {
        get { shownRuntime.chatLatestPreviews }
        set { shownRuntime.chatLatestPreviews = newValue }
    }
    var latestPreviewsInFlight: Set<String> {
        get { shownRuntime.latestPreviewsInFlight }
        set { shownRuntime.latestPreviewsInFlight = newValue }
    }
    var latestPreviewsFailedAt: [String: Date] {
        get { shownRuntime.latestPreviewsFailedAt }
        set { shownRuntime.latestPreviewsFailedAt = newValue }
    }
    var latestPreviewsFailureLogged: Set<String> {
        get { shownRuntime.latestPreviewsFailureLogged }
        set { shownRuntime.latestPreviewsFailureLogged = newValue }
    }
    var desktopViewsCursor: [String: TimeInterval] {
        get { shownRuntime.desktopViewsCursor }
        set { shownRuntime.desktopViewsCursor = newValue }
    }
    @Published var sessionMutationID: String?
    /// Per-mutation token so a stale mutation's defer never clears a newer
    /// mutation's `sessionMutationID` while switches/disconnects still unblock it.
    var sessionMutationToken: UUID?
    @Published var isRefreshingSessionCatalog = false
    /// Catalog reads on their way over a list Hermes may have changed since
    /// (`chatListShownIsStale`), by the scope each reads: the Chats list
    /// says "Updating…" while its own scope has one (issue 2706). Changed
    /// only by reads over a stale list, so the list's routine reads over a
    /// fresh one publish nothing.
    @Published var staleChatListReads: [SessionCatalogOwner: Int] = [:]
    /// The list on screen was read before the app last went to the
    /// background: it may be out of date until the next read lands.
    var chatListPredatesBackground = false
    /// Whose work the Chats search follows, none while it's empty
    /// (BotWorkSearch.swift).
    var searchedWorkFollowed: Set<String> = []
    /// Whether `sessions` is the catalog Hermes answered for the dashboard
    /// profile on screen (see SessionCatalogLoad.swift).
    @Published var sessionCatalogLoadState = SessionCatalogLoadState()

    /// The list's own first catalog read while it runs.
    var sessionCatalogFirstRead: SessionCatalogFirstRead?
    @Published var activeSessionId: String? {
        didSet {
            // Whose chat it is: the dashboard in scope as it opened, so a
            // chat opened on another combined dashboard's runtime acts there.
            noteChatOnScreenDashboard()
            refreshActiveChatScrollSessionIdentity()
            if oldValue != activeSessionId {
                // Read replies aloud follows only the open chat's turn.
                messageReadAloudController.stopFollowing { self.eventBelongsToActiveSession($0) }
                // A new id for the same conversation (a resume rotating it)
                // keeps what the list noted about it: still not shown
                // (issue 4390).
                let rebound = leftChatIsChatOnScreen(oldValue)
                noteChatLeft(oldValue)
                if rebound {
                    if chatLeftForList == oldValue { chatLeftForList = activeSessionId }
                    if chatListClosedForOpen == oldValue { chatListClosedForOpen = activeSessionId }
                } else {
                    chatLeftForList = nil
                    chatListClosedForOpen = nil
                }
                noteActiveChatSeen()
                // A file lookup's "isn't on the server" was about the chat
                // left, and an answer still coming is too.
                clearWorkspaceLookupNotice()
                workspaceRevealGeneration &+= 1
                // The chat New Chat made takes the New Chat's draft only
                // while it's the one open.
                if let created = shownChat.newChatOpenedSessionID, activeSessionId != created {
                    shownChat.newChatOpenedSessionID = nil
                }
                schedulePendingComposerSendCheck()
                // The dock acts only on word this visit got (issue 2372):
                // another chat, or the same one opened again, reads its
                // goal, loop and heartbeat afresh. A new id for the open
                // chat keeps them.
                // Cleared even while empty, so a read the last visit started
                // can't fill it either.
                let leftChatIsOnScreen = leftChatIsChatOnScreen(oldValue)
                let sameChat = leftChatIsOnScreen
                    || sessionControl.sessionID.map(sessionControlIsOpenChat) == true
                if !sameChat { sessionControl.clear() }
                // A far chat's owed resume was the chat left's: another one
                // opened there since is read as it opens (issue 3147).
                if !leftChatIsOnScreen { farChatResumeOwedAfterCallStart = nil }
                // The Model and Context sheets act on the chat they came up
                // over. Another chat taking its place (a notification, an
                // app link) takes them down; a new id for the same
                // conversation leaves them up.
                if !leftChatIsOnScreen {
                    // Only when they're up: assigning false to a flag
                    // already false still publishes AppState, and this runs
                    // on every chat the person opens.
                    if showModelPicker { showModelPicker = false }
                    if showContextSheet { showContextSheet = false }
                    // Usage Details too: it counts as covering the chat, so
                    // the new one's notifications would stay (issue 2740).
                    if sessionUsageTarget != nil { sessionUsageTarget = nil }
                    // The prompt cache's deadline was the chat left's; the
                    // new one's comes with its resume or its first tick.
                    if runtime.promptCacheWarmUntil != nil { runtime.promptCacheWarmUntil = nil }
                    if farChat != nil, chatRuntimeState.promptCacheWarmUntil != nil {
                        updateChatRuntimeState { $0.promptCacheWarmUntil = nil }
                    }
                    // A new chat's baseline was only ever that chat's.
                    if runtime.contextIsBaseline {
                        var next = runtime
                        next.contextIsBaseline = false
                        next.contextMax = 0
                        next.contextUsed = 0
                        next.contextPercent = 0
                        runtime = next
                    }
                    // A failed send's line under the composer was the chat
                    // left's; a reconnect's new id for the same one keeps it.
                    if let failure = sendFailureShown {
                        if errorMessage == failure { errorMessage = nil }
                        sendFailureShown = nil
                    }
                    // So was an error the chat left put there itself (a
                    // bot whose model can't start), which read as the next
                    // chat's until a send cleared it (issue 2801).
                    if let shown = shownChat.chatErrorShown {
                        if errorMessage == shown.message { errorMessage = nil }
                        if chatErrorBehindRoom == shown.message { chatErrorBehindRoom = nil }
                        shownChat.chatErrorShown = nil
                    }
                }
                updateChatOnScreen()
            }
        }
    }
    @Published var activeChatScrollSessionIdentity = ChatScrollSessionIdentity.none
    /// The chat on screen: its transcript and the reply streaming into it
    /// (ChatState, stage 1 of the all-live rework). Views draw it; it is
    /// observed on its own, so its changes don't publish as AppState's,
    /// except its turn's edges (`shownChatEdges`).
    let chatOnScreen = ChatState()
    /// The chat the app acts on: the one on screen, except while an event
    /// of a chat left mid-reply applies to that chat's own state
    /// (`act(on:)`, all-live stage 2). Set only there.
    lazy var shownChat: ChatState = chatOnScreen
    /// The left chat `shownChat` is while one of its events applies; nil
    /// while the app acts on the chat on screen.
    var liveChatScope: LiveChatScope?
    /// Chats left while their reply was still coming, following the rest
    /// of it (all-live stage 2, AppState+BackgroundChats.swift). A chat no
    /// longer followed (closed, released, opened) drops its notice at once
    /// (issue 2655).
    var backgroundChats: [BackgroundChat] = [] {
        didSet { besideChatLive.forget(keeping: backgroundChats) }
    }
    /// The chat kept beside the one on screen in a wide window (all-live
    /// stage 2, AppState+BesideChat.swift), by the ids it answers to. Set
    /// as Open Beside is picked; the chat is followed from the moment it
    /// is left, and the pane draws it while it is.
    @Published var besideChatIDs: Set<String>?
    /// Owning dashboard and profile when the beside pane holds another
    /// combined dashboard's chat; nil when it holds the screen dashboard's.
    @Published var besideChatOwner: FarChatOwner?
    /// Tells the pane beside the chat that its chat's rows or reply moved.
    let besideChatLive = BesideChatLive()
    /// A workstream's chat shown live in its Bot Chat's Work panel, where
    /// the panel sits beside the chat (issue 3771, mockup A;
    /// AppState+WorkBeside.swift). Followed like the pane's chat.
    @Published var workBeside: WorkBesideChat? {
        didSet {
            // Its saved copy only stands in for that opening.
            if workBesideSaved != nil, workBeside?.isOpening != true || workBeside?.openingID != workBesideSaved?.openingID {
                workBesideSaved = nil
            }
        }
    }
    /// That workstream's saved copy, drawn while its chat resumes.
    @Published var workBesideSaved: WorkBesideSavedCopy?
    /// Which workstreams' newest pages were read ahead this run
    /// (AppState+WorkstreamReadAhead.swift).
    var workstreamReadAhead = WorkstreamReadAhead()
    /// A bot's film chat shown in Studio's Room itself (Eric 2026-12-19;
    /// AppState+StudioRoomChat.swift). Followed like the pane's chat.
    @Published var studioRoom: StudioRoomChat?
    /// The Room's open under way (AppState+StudioRoomChat.swift): a newer
    /// one, or the Room leaving, clears it, and the older open shows nothing.
    var studioRoomRequest: UUID?
    /// That open, with its chat's saved copy, drawn until Hermes sends the
    /// chat (AppState+StudioRoomChat.swift).
    @Published var studioRoomOpening: StudioRoomOpening?
    /// That open as a task of its own, which the Room leaving for another
    /// place doesn't cancel and the Room coming back waits on.
    var studioRoomOpenTask: StudioRoomOpenTask?
    /// The film pages whose Room shows the chat (Studio over the app can
    /// stand over Studio's own tab, on the same film): it closes once the
    /// last of them goes.
    var studioRoomOwners: Set<UUID> = []
    /// Counts the times Studio's Room sent its film chat to Conduit's chats:
    /// Studio over the app closes for it.
    @Published var studioOpensChatGeneration: UInt64 = 0
    /// The chats shown in windows of their own (AppState+ChatWindows.swift),
    /// each by the ids it answers to. Followed like the pane's chat.
    @Published var windowChatIDs: [Set<String>] = []
    /// Owning dashboard and profile for chat windows holding another
    /// combined dashboard's chat, keyed by the window's scene key.
    @Published var windowChatOwners: [String: FarChatOwner] = [:]
    /// The chat windows showing their chat now, by scene key, and those
    /// opening their chat again after a relaunch
    /// (AppState+ChatWindowRestore.swift, issue 931).
    var shownChatWindowKeys: Set<String> = []
    var reopeningChatWindowKeys: Set<String> = []
    /// A Mac's main window opened the kept chat windows the system didn't
    /// bring back, once a launch (RootView).
    var reopenedKeptChatWindows = false
    /// The id each kept chat's events came under last, by its key
    /// (AppState+KeptChatSend.swift): where its next message goes.
    var keptChatEventIDs: [String: String] = [:]
    /// Each window's scene phase, the main window's and each chat window's
    /// (AppState+ChatWindows.swift, noteScenePhase).
    var windowScenePhases: [String: ScenePhase] = [:]
    /// Open in Main Window with no main window open: the main window that
    /// opens next shows the chat as it appears, not the list
    /// (V2Shell's first sync).
    var mainWindowOpensChat = false
    /// The app's phase across them, as handleScenePhase last heard it.
    var mergedScenePhase: ScenePhase?
    /// The followed chat a profile switch shows while it lands, by the ids
    /// it's followed under (releaseFollowedChatOnScreen).
    var followedChatShownBySwitch: Set<String>?
    /// The catalog row of the chat on screen, taken when it opened: leaving
    /// it later follows that row's chat, though Hermes may since have made
    /// the id it's open under another listed chat's own (issue 2655).
    /// Kept with the ids the chat was open under, so a path that sets the
    /// chat on screen another way never reads another chat's row, and as
    /// the row read then, so the chat stays itself once its row leaves the
    /// catalog (issue 2764).
    var rowOfChatOnScreen: (row: SessionSummary, openIDs: Set<String>, dashboardID: UUID?, profile: String)?
    /// The chat on screen's turn edges, passed on as AppState's changes
    /// (`ChatState.edgeChanges`).
    var shownChatEdges: AnyCancellable?
    /// The bot on screen: its scheduled jobs so far (BotState, stage 1 of
    /// the all-live rework). Its changes publish as AppState's.
    let screenBot = BotState()
    /// The bot work acts on: the one on screen's, or, while a surface shows
    /// another dashboard's profile in place (Tasks, `FarBotScope`), that
    /// one's own, kept apart so its jobs never land on the screen's.
    var shownBot: BotState { farBotScope?.bot ?? screenBot }
    var shownBotChanges: AnyCancellable?
    /// Keeps BotFaceDirectory in step with the bots shown, on screen and on
    /// the other combined dashboards.
    var botFaceDirectoryUpdates: AnyCancellable?
    var otherBotFaceDirectoryUpdates: AnyCancellable?
    /// The chat on screen's own activity (`ChatState`): its title, plan
    /// card, refresh, branch and rewind, its agents, and replies streaming
    /// to another device.
    var chatCards: ChatCardsModel { shownChat.chatCards }
    var activeSessionTitle: String {
        get { shownChat.activeSessionTitle }
        set { shownChat.activeSessionTitle = newValue }
    }
    var isChatRefreshing: Bool {
        get { shownChat.isChatRefreshing }
        set { shownChat.isChatRefreshing = newValue }
    }
    var isBranchingChat: Bool {
        get { shownChat.isBranchingChat }
        set { shownChat.isBranchingChat = newValue }
    }
    var isRewindingTurns: Bool {
        get { shownChat.isRewindingTurns }
        set { shownChat.isRewindingTurns = newValue }
    }
    var slashPromptRefusedDuringRewindIn: String? {
        get { shownChat.slashPromptRefusedDuringRewindIn }
        set { shownChat.slashPromptRefusedDuringRewindIn = newValue }
    }
    var activeAgents: Int {
        get { shownChat.activeAgents }
        set { shownChat.activeAgents = newValue }
    }
    var delegateAgents: [DelegateAgentActivity] {
        get { shownChat.delegateAgents }
        set { shownChat.delegateAgents = newValue }
    }
    var activeChatRepliesElsewhere: Bool {
        get { shownChat.activeChatRepliesElsewhere }
        set { shownChat.activeChatRepliesElsewhere = newValue }
    }
    /// Bumped on every write to `messages`.
    var chatTranscriptRevision: UInt64 { shownChat.transcriptRevision }
    /// A message an Artifacts screen asked to show; the chat scrolls to it
    /// once its transcript has the row (AppState+Artifacts).
    @Published var pendingArtifactReveal: ArtifactReveal?
    /// Every chat Hermes waits on the user in, every profile's (issue 1705;
    /// AppState+NeedsYou). Its own observable, as `chatCards`.
    let needsYou = NeedsYouStore()
    /// The Bots, Sessions and Tasks tabs' dots (AppState+TabMarks).
    let tabMarks = TabMarksStore()
    var needsYouWidgetGeneration: UInt64 = 0
    /// A finished pass of this dashboard's waits, published once the other
    /// combined dashboards' reads beside it end.
    var needsYouWidgetPendingPass: (dashboardID: UUID?, generation: UInt64)?
    /// An other combined dashboard's waits failed to read since the last
    /// publish: the widget keeps its stamp (and lets it expire).
    var needsYouWidgetFarReadFailed = false
    var needsYouWidgetStoreOverride: NeedsYouWidgetStore?
    var needsYouWidgetReloadOverride: (() -> Void)?
    @Published var needsYouWidgetRequest: NeedsYouWidgetRequest?
    /// The other combined dashboards' reads, coalesced apart from this one's.
    let otherCombinedReads = ReadCoalescer()
    /// A chat opened from the Needs you list or banner, to scroll to its
    /// waiting card once its transcript has it.
    @Published var pendingNeedsYouReveal: NeedsYouReveal?
    /// Cached once per transcript mutation so view updates do not rescan the full history.
    var pendingClarifyMessageID: String? { shownChat.pendingClarifyMessageID }
    /// What that card is, for the jump button's words.
    var pendingDecisionKind: PendingDecisionKind { shownChat.pendingDecisionKind }
    /// The chat on screen's transcript (`ChatState.messages`, which also
    /// keeps its revision and waiting card current).
    var messages: [ChatMessage] {
        get { shownChat.messages }
        set {
            shownChat.messages = newValue
            // A left chat's rows aren't the ones on screen.
            guard actingOnChatOnScreen else { return }
            advanceChatViewportExpectedTranscriptRevisionIfNeeded()
            // Hermes' rows take over from the saved copy's in the same
            // update: the chat view draws one or the other, never a mix, and
            // rows with the same id stay where they are (#1533). A picked
            // chat's copy over another live chat (a tapped notification's,
            // shown before its open) stays: those rows are the other chat's,
            // still answering under it, and the picked chat's own open
            // replaces the copy.
            if !messages.isEmpty, let copy = offlineChatPresentation,
               !(copy.isPickedChat && !copy.chatSessionIDs.contains(activeSessionId ?? "")) {
                offlineChatPresentation = nil
            }
        }
    }
    /// The chat on screen's saved copy, shown while the server has not
    /// answered yet (`ChatState.offlineChatPresentation`).
    var offlineChatPresentation: OfflineChatPresentation? {
        get { shownChat.offlineChatPresentation }
        // A message waiting for the chat on screen follows what's shown.
        set {
            let oldValue = shownChat.offlineChatPresentation
            shownChat.offlineChatPresentation = newValue
            if (oldValue == nil) != (offlineChatPresentation == nil) { updateChatOnScreen() }
            guard pendingComposerSend != nil else { return }
            if (oldValue == nil) != (offlineChatPresentation == nil)
                || oldValue?.chatSessionIDs != offlineChatPresentation?.chatSessionIDs {
                schedulePendingComposerSendCheck()
            }
        }
    }
    /// The Chats list as it was last shown on this phone, listed while this
    /// scope's live list hasn't landed (a launch, a profile switch).
    /// Presentation only, like the saved copy: nothing that resumes, routes
    /// or sends reads it.
    @Published var savedChatList: SavedChatListPresentation? {
        didSet { savedChatListRevision &+= 1 }
    }
    var savedChatListRevision = 0
    var listedSessionsCache: (key: ListedSessionsKey, rows: [SessionSummary])?
    /// A chat tapped in the saved list: it opens once the live list lands,
    /// ahead of the automatic resume.
    var chatPickedFromSavedList: SavedChatListPick?
    /// The Bot Chats left this run, by dashboard and bot (`keepBotChatCopy`).
    var keptBotChatCopies: [String: KeptBotChatCopy] {
        get { shownRuntime.keptBotChatCopies }
        set { shownRuntime.keptBotChatCopies = newValue }
    }
    /// The dashboards whose Bot Chat copies on the phone were read into
    /// `keptBotChatCopies` this run (`readKeptBotChatCopies`).
    var botChatCopiesReadFromDisk: Set<UUID> = []
    /// The dashboards already asked to turn the new way of working on
    /// since Conduit opened (AppState+ManagedWork).
    var managedWorkTold: Set<UUID> = []

    /// The last chats left after Load earlier brought in older rows, newest
    /// last (`keepLeftBackfilledTranscript`).
    var leftBackfilledTranscripts: [LeftBackfilledTranscript] {
        get { shownRuntime.leftBackfilledTranscripts }
        set { shownRuntime.leftBackfilledTranscripts = newValue }
    }
    /// The bot the chat on screen was open for, taken before a bot open
    /// notes its destination's ids (`noteBotChatOpen`): the destination can
    /// share the id the chat on screen is open as.
    var outgoingBotChatCopyOwner: (sessionID: String, bot: String?)?
    /// The scope whose list in memory came from Hermes after the saved files
    /// were last wiped, and so may be saved.
    var savableChatListScope: WidgetWorkspaceID?
    /// Persisted-history pagination window of the active conversation
    /// (`ChatState.persistedTranscriptWindow`).
    var persistedTranscriptWindow: PersistedTranscriptWindowState? {
        get { shownChat.persistedTranscriptWindow }
        set { shownChat.persistedTranscriptWindow = newValue }
    }
    @Published var chatResumeBehavior: ChatResumeBehavior = .continueWhereLeftOff
    @Published var chatReturnSurface: ChatReturnSurface = .conversation
    /// One-shot request for MainView to present the sessions drawer as the
    /// preferred return surface. MainView consumes the latest value once per
    /// increment; the request is only issued for qualifying returns (cold
    /// launch or a real background → active transition) when the preference
    /// is `.sessions` and no explicit navigation or modal owns the surface.
    @Published var preferredReturnSurfaceRequest: UInt64 = 0
    @Published var chatResumeRestorationRequest: ChatResumeRestorationRequest?
    @Published var chatViewportTransitionGeneration: UInt64 = 0
    /// Counts the user's own moves on the chat screen (a chat, a Bot Chat or
    /// a new chat opened, Back), not the viewport transitions Conduit begins
    /// by itself (a refresh, a resumed chat replaced): a tap's route stands
    /// down on these alone (issue 3587).
    var chatNavigationGeneration: UInt64 = 0
    /// Counts the times the user left the chat's screen (`noteChatScreenLeft`):
    /// an open that already put its chat up when they did lands under the
    /// list, and doesn't bring the screen back over it.
    var chatScreenLeaves: UInt64 = 0
    /// Keeps the current transcript visible while a notification destination is
    /// being prepared, so the chat never appears to jump to an empty canvas.
    @Published var isOpeningNotificationSession = false
    /// Runtime ids of conversations with a dedicated `session.compress` RPC
    /// in flight. Manual compression is LLM-bound and can take minutes, so
    /// the chat shows a small "Compressing…" affordance while the ACTIVE
    /// conversation is compressing, and a second `/compress` for the same
    /// conversation is refused. Per-session on purpose, matching upstream
    /// Desktop's `compressInFlightRef`: compressions of different
    /// conversations run concurrently.
    @Published var compressingSessionIDs: Set<String> = []
    /// Conversations the GATEWAY reports as actively compacting
    /// (`status.update` `kind: "compacting"`), or whose manual compression
    /// answered `status: "pending"` — server-side compression still running
    /// after the local RPC ended. Distinct from `compressingSessionIDs`
    /// (local RPC in-flight): the RPC can return while the host keeps
    /// compressing, and only the `compacted` edge (or an authoritative
    /// reconnect, which invalidates unverified gateway state) clears it.
    @Published var serverCompactingSessionIDs: Set<String> = []
    var serverCompactionClaims: [String: ServerCompactionClaim] = [:]
    /// Scheduled bounded-expiry tasks per claim runtime id; replaced on
    /// refresh, cancelled when the claim clears early.
    var serverCompactionClaimExpiryTasks: [String: Task<Void, Never>] = [:]
    /// Terminal-compaction generations per conversation runtime id, bumped by
    /// every authoritative terminal signal (`compacted` edges and terminal
    /// `session.compress` results).
    var serverCompactionTerminalGenerations: [String: Int] = [:]
    /// The chat on screen's turn (`ChatState.turnState`). What follows a
    /// change outside the chat stays here.
    var turnState: TurnState {
        get { shownChat.turnState }
        set {
            let oldValue = shownChat.turnState
            shownChat.turnState = newValue
            guard oldValue != turnState else { return }
            // A left chat's turn changes nothing on screen.
            guard actingOnChatOnScreen else { return }
            // A message waiting for this chat goes once it takes one.
            schedulePendingComposerSendCheck()
            // A running turn keeps the backdrop drifting; only its edges
            // are reported, not every streamed token.
            InteractionIdleState.shared.setTurnRunning(turnState.isRunning)
            // Its reply sends no push while the chat is on screen.
            updateChatOnScreen()
            if oldValue.isRunning, !turnState.isRunning, turnElsewhereMessageReadID != nil {
                turnElsewhereReadTurnEnded = true
            }
        }
    }
    /// Whether `turnState` may have missed server-side turn edges
    /// (`ChatState.turnStateIsStale`).
    var turnStateIsStale: Bool {
        get { shownChat.turnStateIsStale }
        set { shownChat.turnStateIsStale = newValue }
    }
    /// Session identities with a locally-observed running turn at the last
    /// scene transition (empty = no continuity evidence). A foreground probe
    /// whose working/waiting row matches one of these ids continues a turn
    /// Conduit already knows — the fast observational path. A working/waiting
    /// row WITHOUT this evidence may be a turn another surface started while
    /// Conduit was suspended, so liveness alone must not stand in for
    /// transcript freshness. Captured at the transition (before
    /// reconciliation resets any state), consumed by exactly one foreground
    /// refresh.
    var preSuspensionTurnRunningSessionIDs: Set<String> = []
    /// Armed by a real `.background` transition and consumed synchronously by
    /// the next `.active` transition: the socket can die while suspended, so
    /// bounded persisted-history activity from another surface could have
    /// been missed. Overlay (`.inactive`) dips keep the socket alive — live
    /// events keep flowing — so they observe but do not arm the freshness
    /// check.
    var foregroundFreshnessCheckArmed = false
    /// Whether the visible persisted transcript may be MISSING rows
    /// (`ChatState.transcriptFreshnessIsStale`).
    var transcriptFreshnessIsStale: Bool {
        get { shownChat.transcriptFreshnessIsStale }
        set { shownChat.transcriptFreshnessIsStale = newValue }
    }
    @Published var busyInputMode: BusyInputMode = .steer
    /// The far chat's own display settings and busy mode, read on its
    /// dashboard (AppState+FarChatSettings.swift); nil with no far chat.
    @Published var farChatSettings: FarChatSettings?
    var farChatSettingsTask: Task<Void, Never>?
    @Published var displayPreferences = ProfileDisplayPreferences() {
        // Kept on the device too, so the saved chats draw as Settings says
        // before the host answers (offline from launch).
        didSet { if displayPreferences != oldValue { rememberDisplayPreferences() } }
    }
    /// The profile's `timezone` config value ("" = the server's local time)
    /// and the profile it was read for. Hermes runs cron schedules in it.
    @Published var profileTimeZoneSetting: (profile: String, value: String)?
    /// The running turn's live reply text and thinking card, on their own
    /// object (`ChatState.liveTurn`).
    var liveTurn: LiveTurnProjection { shownChat.liveTurn }
    /// An explicit user-send request lets ChatView scroll after SwiftUI has
    /// inserted the outgoing bubble, even if the user previously browsed up.
    @Published var chatScrollRequest = 0
    /// The message the last send took out of a composer (SentBubbleDrip):
    /// nil when what moved the chat to its end was anything else.
    var composerDeparture: SentBubbleDeparture?
    @Published var chatScrollToTopRequest = 0
    /// Bumped once an unread chat's open has its transcript in, or as it
    /// opens when its saved rows end mid-turn (#1533): ChatView lands it at
    /// the start of its first unread reply (#365, issue 5670), taking it once
    /// (takeChatReplyStartLanding), also when it mounts after the bump.
    @Published var chatReplyStartLandingRequest = 0
    var chatReplyStartLandingTaken = 0
    /// Which reply that landing is for.
    var chatReplyStartLanding = ReplyStartLanding.latestReply
    /// The ids a tapped reply push names, while its open runs: that open
    /// lands at the start of the latest reply as an unread chat's does,
    /// even when the list hasn't read the reply yet (issue 4225).
    var notificationReplyLandingIDs: Set<String> = []
    /// The same while a far dashboard's chat opens in place for a tapped
    /// reply push, which begins no open attempt here.
    var farNotificationReplyLandingIDs: Set<String> = []
    /// A tapped notification's chat put up as the tap came in, before its
    /// route could run (`showNotificationChatWhileItOpens`).
    var notificationChatShownEarly: NotificationChatShownEarly?

    /// Bumped on every write to `sessions`.
    var sessionsRevision = 0
    /// Private guest chats each dashboard's plugin lists (GET /guests'
    /// private_sessions): the owner's Chats list leaves them out.
    var guestPrivateSessions: [UUID: Set<String>] = [:] {
        didSet {
            guard guestPrivateSessions != oldValue else { return }
            activeProfileSessionsCache = nil
            listedSessionsCache = nil
            objectWillChange.send()
        }
    }
    /// Who started the Shared chats guests did, by chat id, from the same read
    /// (GET /guests' shared_sessions): the label on those rows. A chat not in
    /// it has none.
    var guestChatStarters: [UUID: [String: GuestChatStarter]] = [:] {
        didSet { if guestChatStarters != oldValue { objectWillChange.send() } }
    }
    /// When each dashboard's Private guest chats were last asked for, so a chat list read asks again at most every 10 s.
    var guestPrivateReadAt: [UUID: Date] = [:]
    /// Sequence allocated when a Private-session request starts on each dashboard.
    var guestPrivateReadGeneration: [UUID: Int] = [:]
    /// The last read begun when a guest's name was changed here: it and older ones may still answer with the old one.
    var guestStarterEditGeneration: [UUID: Int] = [:]
    /// Last successful answer by start sequence. Failed reads never advance this watermark.
    var guestPrivateAppliedGeneration: [UUID: Int] = [:]
    /// Each profile's archived calls as last read, which a catalog read
    /// within their lifetime takes again (issue 2357).
    var archivedCallsReads: [String: ArchivedCallsRead] = [:]
    /// The scope the catalog last committed for: a read that lists the same
    /// rows for it again skips the work that follows a change (issue 2357).
    var catalogCommitOwner: SessionCatalogOwner?
    var activeProfileSessionsCache: (key: ActiveProfileSessionsKey, rows: [SessionSummary])?

    /// Bumped on every write to `cronSessions`.
    var cronSessionsRevision = 0
    var activeProfileCronSessionsCache: (key: ActiveProfileCronSessionsKey, rows: [SessionSummary])?

    // MARK: - Bot Mode (AppState+BotMode.swift)

    /// Lifecycle of the Bot Mode capability probe. `profiles.list` is the
    /// capability call: a gateway old enough to lack the method has no
    /// Bot Mode, and the UI degrades to "requires a newer Hermes gateway"
    /// without blocking Sessions or anything else.
    var botModePhase: BotModePhase {
        get { shownRuntime.botModePhase }
        set {
            // Device names count only until the gateway shows bot looks.
            let oldValue = shownRuntime.botModePhase
            shownRuntime.botModePhase = newValue
            guard actingOnRuntimeOnScreen else { return }
            if oldValue != botModePhase { persistSiriProfileNames() }
        }
    }
    /// The read-only roster, as Hermes last answered on this dashboard.
    /// Hermes remains authoritative: the copy the Bots list keeps to open on
    /// (`shownBotRoster`) only stands in until it answers, and nothing
    /// writes from that copy.
    var botRoster: [BotProfile] {
        get { shownRuntime.botRoster }
        set {
            shownRuntime.botRoster = newValue
            guard actingOnRuntimeOnScreen else { return }
            stampMainBotConduitName()
            invalidateBotOwnershipCache()
            publishWidgetSnapshot()
            syncInboxWidgetSources()
        }
    }
    var isRefreshingBotRoster: Bool {
        get { shownRuntime.isRefreshingBotRoster }
        set { shownRuntime.isRefreshingBotRoster = newValue }
    }
    /// Bot avatars from each profile's gateway asset store (the same pictures
    /// Hermes Desktop shows), keyed by profile name. Runtime-only, fenced by
    /// the roster epoch, cleared at the server-identity boundary.
    var botAvatarImages: [String: UIImage] {
        get { shownRuntime.botAvatarImages }
        set { shownRuntime.botAvatarImages = newValue }
    }
    /// Bumped by an explicit roster reload so rows re-fetch their avatar
    /// (another client may have changed it; the roster carries no version).
    var botAvatarGeneration: Int {
        get { shownRuntime.botAvatarGeneration }
        set { shownRuntime.botAvatarGeneration = newValue }
    }
    /// When `reloadBotRoster` last asked for every picture again.
    var botAvatarsReloadedAt: Date? {
        get { shownRuntime.botAvatarsReloadedAt }
        set { shownRuntime.botAvatarsReloadedAt = newValue }
    }
    /// The same, by dashboard: a pull asks again only for that
    /// dashboard's pictures, so another's phone copies stay fresh.
    var botPicturesPulledAt: [UUID: Date] = [:]
    var botAvatarFetchedGeneration: [String: Int] {
        get { shownRuntime.botAvatarFetchedGeneration }
        set { shownRuntime.botAvatarFetchedGeneration = newValue }
    }
    /// When each bot's picture last came from Hermes, by dashboard and
    /// name. Kept across switches (unlike the generation above), so a
    /// switch back within `botPictureRecheckInterval` shows the phone's
    /// copy instead of downloading it again.
    var botPictureFetchedAt: [String: Date] = [:]
    /// Each bot's picture revision as the plugin last gave it, by
    /// dashboard and name like `botPictureFetchedAt` and kept as long, so a
    /// picture changed on the host while another dashboard showed is read
    /// again on the way back (desktop issue 2086).
    var botPictureSeenRevisions: [String: String] = [:]
    /// How many times each picture's revision moved, by dashboard and name:
    /// a fetch that started before a move doesn't settle the picture.
    var botPictureMoves: [String: Int] = [:]
    /// Counts each dashboard's picture revision asks, so an older answer
    /// landing after a newer one for the same dashboard is dropped. Kept
    /// dashboards ask too (a far roster read), so one dashboard's ask never
    /// drops another's.
    var botPictureCheckSerials: [UUID: Int] = [:]
    /// Name to the generation its in-flight fetch serves, so a newer
    /// generation can start its own fetch instead of being deduped away.
    var botAvatarFetchInflight: [String: Int] {
        get { shownRuntime.botAvatarFetchInflight }
        set { shownRuntime.botAvatarFetchInflight = newValue }
    }
    /// Each bot's picture revision as the plugin last gave it ("" for
    /// none), part of a face's fetch id so a moved one is read again
    /// (desktop issue 2086).
    var botPictureRevisions: [String: String] {
        get { shownRuntime.botPictureRevisions }
        set { shownRuntime.botPictureRevisions = newValue }
    }
    /// Each picture write this app makes takes the next serial, kept per
    /// profile, so a roster or asset read that started before the write
    /// never puts the older picture back.
    var profileAvatarWriteSerial = 0
    var profileAvatarLastWrite: [String: Int] = [:]
    /// The running photo sync; each roster read queues the next behind it.
    var profileAvatarSyncTask: Task<Void, Never>? {
        get { shownRuntime.profileAvatarSyncTask }
        set { shownRuntime.profileAvatarSyncTask = newValue }
    }
    /// Each profile's last queued photo write. Writes to one profile run in
    /// the order they were asked for, so the latest one lands last.
    var profilePhotoWriteQueue: [String: Task<String?, Never>] = [:]
    /// `profiles.list` `bot_mode_protocol`: the backend teaches bots the
    /// teammate-messaging protocol itself, so a new bot's SOUL stays
    /// identity-only.
    var botRosterSupportsProtocol: Bool {
        get { shownRuntime.botRosterSupportsProtocol }
        set { shownRuntime.botRosterSupportsProtocol = newValue }
    }
    /// Bumped at every server-identity boundary; responses captured under an
    /// older epoch are dropped, so a stale async roster can never overwrite
    /// the state of a different dashboard/profile.
    var botRosterEpoch: Int {
        get { shownRuntime.botRosterEpoch }
        set { shownRuntime.botRosterEpoch = newValue }
    }
    /// Ownership token for the in-flight roster refresh: only the refresh
    /// that captured the CURRENT token may release the single-flight flag,
    /// so no superseded refresh can clear a newer one's claim and no
    /// identity change can strand the flag.
    var botRosterRefreshToken: UUID? {
        get { shownRuntime.botRosterRefreshToken }
        set { shownRuntime.botRosterRefreshToken = newValue }
    }

    var botRosterRefreshFlight: BotRosterRefreshFlight? {
        get { shownRuntime.botRosterRefreshFlight }
        set { shownRuntime.botRosterRefreshFlight = newValue }
    }
    /// Bot chats belong to the BOT's profile, not the dashboard's. Every
    /// re-resume of an open bot chat (reconnect, refresh, preserve-current
    /// sync) consults this in-memory registry to scope the resume RPC; it is
    /// never persisted — a canonical Bot Chat has no client-side pointer.
    /// Bot profile ownership per canonical-chat session id (runtime id,
    /// stored id, and every adopted alias). Superseded runtime ids are
    /// deliberately KEPT, never pruned on resume/compression rebinding:
    /// late lifecycle, stream, and compaction events may still arrive
    /// addressed to an old runtime id and must keep resolving to the right
    /// bot profile — dropping the alias would misroute those events into
    /// the ordinary dashboard scope. The map is runtime-only (cleared at
    /// the server-identity boundary in `invalidateBotModeState`) and grows
    /// by one entry per rebound id, which is bounded by how often a bot
    /// chat's runtime id is actually rebound. If a provably-dead alias
    /// lifecycle point ever exists upstream (e.g. an explicit
    /// session-destroyed event), a bounded cleanup could hook there —
    /// none exists today, so correctness wins over the small dictionary.
    var botChatSessionProfiles: [String: String] {
        get { shownRuntime.botChatSessionProfiles }
        set { shownRuntime.botChatSessionProfiles = newValue }
    }
    /// The bot's display label per canonical-chat session id — the title a
    /// restored Bot Chat presents. Runtime-only like the registry above (same
    /// lifetime: entries are kept until the server-identity boundary, with no
    /// per-session eviction, because a late lifecycle event can still arrive
    /// addressed to an id that is no longer live), and
    /// persisted into a `SessionReference`'s `botLabel` when the conversation
    /// becomes the workspace's last-selected one, so a cold launch can show
    /// the bot's name before the roster has loaded.
    var botChatSessionLabels: [String: String] {
        get { shownRuntime.botChatSessionLabels }
        set { shownRuntime.botChatSessionLabels = newValue }
    }
    /// The workspace profiles each bot's Bot Chat was registered under
    /// (`DashboardRuntime.botChatWorkspaceProfiles`).
    var botChatWorkspaceProfiles: [String: Set<String>] {
        get { shownRuntime.botChatWorkspaceProfiles }
        set { shownRuntime.botChatWorkspaceProfiles = newValue }
    }
    var botChatOpenFlights: [String: BotChatOpenFlight] = [:]
    /// Opens of a Bot Chat's saved copy on their way (`showKeptBotChat`):
    /// until the copy is up, its chat looks live with none of its rows shown.
    var savedBotChatOpens = 0
    @Published var botChatOnItsWay: BotChatOnItsWay? {
        didSet {
            guard oldValue != botChatOnItsWay else { return }
            updateChatOnScreen()
            // The cover went, and with it nothing covers the chat it showed.
            if oldValue != nil, botChatOnItsWay == nil { noteActiveChatSeen(respectingMarks: true) }
        }
    }
    /// The bot a list of bots just marked as coming, from the tap until its
    /// open begins its navigation (`botChatOnItsWay` takes over there): the
    /// screen pushed as the list closes is covered from its first frame.
    @Published var botChatMarkedComing: BotChatMarkedComing?
    /// Counts the Bot Chat opens asked for, a list's tap
    /// (`beginOpeningBotChat`) or a link's or card's (`openLinkedBotChat`):
    /// one waiting for the connection stands down for any newer one.
    var botChatOpenRequests = 0
    /// The request of a link's or card's Bot Chat open still waiting for the
    /// connection or the roster (`openLinkedBotChat`), before any open is on
    /// its way: Back stands it down (issue 2792).
    var linkedBotChatWaitingRequest: Int?
    /// Why a Bot Chat opened from a list of bots didn't open, for that list
    /// to show (`openBotChatFromList`); the list takes it.
    @Published var botsListNotice: String?

    /// Every id the client can POSITIVELY attribute to Bot Mode right now: the
    /// roster's canonical registry (id + lineage tip) and the runtime
    /// registry. Restoration and sessions-list hygiene both read this instead
    /// of re-deriving the rule, so they can never disagree about whether an id
    /// belongs to a bot's forever chat.
    /// Derived once per evidence change. Both of its sources are cold paths
    /// (a roster refresh, a bot-chat open), while its readers are hot: the
    /// sidebar projection runs on render and `presentationProfile(for:)` runs
    /// on every stream/tool/approval event, and the registry keeps aliases for
    /// the process lifetime — so rebuilding the value per read would scan a
    /// growing roster on the event path.
    var cachedBotOwnership: (generation: Int, ownership: SessionBotOwnership)? {
        get { shownRuntime.cachedBotOwnership }
        set { shownRuntime.cachedBotOwnership = newValue }
    }
    var botOwnershipGeneration: Int {
        get { shownRuntime.botOwnershipGeneration }
        set { shownRuntime.botOwnershipGeneration = newValue }
    }

    /// Whether the roster on hand was verified since the CURRENT connection
    /// began. Cleared whenever a connection (or reconnect) is established, so
    /// absence evidence can never outlive the socket that produced it.
    var botRosterVerifiedForCurrentConnection: Bool {
        get { shownRuntime.botRosterVerifiedForCurrentConnection }
        set { shownRuntime.botRosterVerifiedForCurrentConnection = newValue }
    }

    // MARK: - Runtime (AppState+UIState.swift)

    /// When a Pulse feed read last landed, and for which dashboard
    /// (PulseFeed.swift).
    var pulseFeedAppliedAt: (dashboard: UUID?, at: Date)? {
        get { shownRuntime.pulseFeedAppliedAt }
        set { shownRuntime.pulseFeedAppliedAt = newValue }
    }

    var runtime: RuntimeState {
        get { shownRuntime.runtime }
        set { shownRuntime.runtime = newValue }
    }
    /// A file path tapped in a reply, for the open chat's Folder tab to
    /// show (AppState+Workspace.swift).
    @Published var workspaceReveal: WorkspaceReveal?
    /// Counts file taps, so a slow lookup for an earlier one is dropped.
    var workspaceRevealGeneration = 0
    /// The "isn't on the server" notice the last file lookup put above the composer.
    var workspaceLookupNotice: String?
    /// The notice the lookup's covered, shown again when the lookup's goes.
    var workspaceNoticeUnder: (text: String, systemImage: String)?
    /// Counts the tools Hermes finished that may have changed files, so an
    /// open Folder tab reads its folders again.
    @Published var workspaceChanges = 0
    var gatewayDiagnostics: GatewayDiagnostics? {
        get { shownRuntime.gatewayDiagnostics }
        set { shownRuntime.gatewayDiagnostics = newValue }
    }
    var gatewayDiagnosticsLoading: Bool {
        get { shownRuntime.gatewayDiagnosticsLoading }
        set { shownRuntime.gatewayDiagnosticsLoading = newValue }
    }
    /// Restart Gateway's progress and outcome, and the dashboard it belongs
    /// to (AppState+GatewayRestart.swift).
    var gatewayRestart: GatewayRestartSlot {
        get { shownRuntime.gatewayRestart }
        set { shownRuntime.gatewayRestart = newValue }
    }
    var gatewayRestartTask: Task<Void, Never>? {
        get { shownRuntime.gatewayRestartTask }
        set { shownRuntime.gatewayRestartTask = newValue }
    }
    /// Update Hermes in Settings > Connection, and the dashboard it belongs
    /// to (AppState+HermesUpdate.swift).
    var hermesUpdate: HermesUpdateState {
        get { shownRuntime.hermesUpdate }
        set { shownRuntime.hermesUpdate = newValue }
    }
    var hermesUpdateDashboardID: UUID? {
        get { shownRuntime.hermesUpdateDashboardID }
        set { shownRuntime.hermesUpdateDashboardID = newValue }
    }
    var hermesUpdateTask: Task<Void, Never>? {
        get { shownRuntime.hermesUpdateTask }
        set { shownRuntime.hermesUpdateTask = newValue }
    }
    /// Test seam: answers Update Hermes' dashboard requests.
    var hermesUpdateRequest: (@MainActor (String, String) async throws -> [String: Any])?
    /// The dashboards a Restart now is under way on (restartGatewayNow): one
    /// at a time on each, however many places show the wait. Another
    /// dashboard's doesn't hold this one's update or restart (issue 2396).
    @Published var gatewayRestartingNowDashboards: Set<UUID?> = []
    /// A Restart now is under way on the dashboard in use.
    var gatewayRestartingNow: Bool { gatewayRestartingNowDashboards.contains(activeDashboardID) }
    /// Why the last Restart now failed, kept here so a wait view opened
    /// after it finished still shows it.
    var gatewayRestartNowFailure: GatewayRestartNow.Failure? {
        get { shownRuntime.gatewayRestartNowFailure }
        set { shownRuntime.gatewayRestartNowFailure = newValue }
    }
    /// The Conduit plugin update's progress and outcome, and the dashboard
    /// it belongs to (AppState+NotifierPluginUpdate.swift).
    var notifierPluginUpdate: NotifierPluginUpdateSlot {
        get { shownRuntime.notifierPluginUpdate }
        set { shownRuntime.notifierPluginUpdate = newValue }
    }
    var notifierPluginUpdateTask: Task<Void, Never>? {
        get { shownRuntime.notifierPluginUpdateTask }
        set { shownRuntime.notifierPluginUpdateTask = newValue }
    }
    /// Ends a run whose steps went quiet past their limit (NotifierPluginUpdater.stallLimit).
    var notifierPluginUpdateWatchdog: Task<Void, Never>? {
        get { shownRuntime.notifierPluginUpdateWatchdog }
        set { shownRuntime.notifierPluginUpdateWatchdog = newValue }
    }
    /// Dashboard and profile pairs Conduit already tried to pair on its own
    /// this launch, so a refused or failed pairing isn't retried on every
    /// connect.
    var automaticPairingAttempts: Set<String> = []
    /// Bumped per plugin status request; the accepted one is the newest
    /// request whose answer landed, so an older answer never lands over a
    /// newer one, but still lands when a newer request failed.
    var notifierPluginStatusGeneration: Int {
        get { shownRuntime.notifierPluginStatusGeneration }
        set { shownRuntime.notifierPluginStatusGeneration = newValue }
    }
    var notifierPluginStatusAcceptedGeneration: Int {
        get { shownRuntime.notifierPluginStatusAcceptedGeneration }
        set { shownRuntime.notifierPluginStatusAcceptedGeneration = newValue }
    }
    var notifierPluginChannelToldGeneration: Int {
        get { shownRuntime.notifierPluginChannelToldGeneration }
        set { shownRuntime.notifierPluginChannelToldGeneration = newValue }
    }
    /// The dashboards being told which plugin versions to install, one
    /// change at a time (tellNotifierPluginChannel).
    var dashboardsBeingToldPluginChannel: Set<UUID> = []
    /// How often each was told, so a report from before the last time isn't
    /// taken for what it says now (pluginReport).
    var pluginChannelTells: [UUID: Int] = [:]
    /// The list open's shared status read (refreshNotifierPluginStatusOnce),
    /// and the bridge it reads through.
    var notifierPluginStatusSharedRefresh: (bridge: ObjectIdentifier, task: Task<Void, Never>)?
    /// The sweep dropping removed dashboards' relay pairings, one at a time
    /// (dropRelayPairingsOfRemovedDashboards); a sweep asked meanwhile runs
    /// after it.
    var relayPairingSweep: Task<Void, Never>?
    var relayPairingSweepAgain = false
    var relayPairingSweepSaved: Set<UUID> = []
    var modelVisibility: ModelVisibility {
        get { shownRuntime.modelVisibility }
        set { shownRuntime.modelVisibility = newValue }
    }
    /// The model sheet's pinned and recent models, for the active dashboard.
    var modelQuickPicks: ModelQuickPicks {
        get { shownRuntime.modelQuickPicks }
        set { shownRuntime.modelQuickPicks = newValue }
    }

    // MARK: - UI state (AppState+Pulse.swift, AppState+UIState.swift)

    @Published var themePreference: ThemePreference {
        didSet {
            defaults.set(themePreference.rawValue, forKey: themePreferenceKey)
        }
    }
    /// V2 split: the open chat shows beside the list column, whatever page
    /// that column has (`showSidebar` can be true meanwhile).
    var chatShownBesideList = false
    @Published var showSidebar = false {
        didSet {
            // Closing the drawer uncovers the open chat (#454), unless it
            // closed to open something else (noteChatUncovered).
            // A list of bots closing for another bot's chat uncovers nothing:
            // that chat's cover shows (botChatCoversOpenChat).
            if oldValue, !showSidebar { noteChatUncovered() }
            // Covering it (Back to the list, the drawer opening) leaves it:
            // what it showed until now was seen, and nothing after (issue
            // 4390). The list it returns to reads the catalog again
            // (refreshCatalogAfterLeavingChat, from RootView, whenever the
            // chat is covered).
            // Under a Bot Chat's cover it already wasn't showing: nothing to
            // note, but it isn't left again either.
            if !oldValue, showSidebar {
                if !botChatCoversOpenChat { noteChatLeft(activeSessionId) }
                chatLeftForList = activeSessionId
                chatListClosedForOpen = nil
            }
            if oldValue != showSidebar { updateChatOnScreen() }
            // The drawer covers the chat, so its live rows need not redraw at
            // streaming cadence while it is up or animating (liveRowsHidden).
            if showSidebar {
                pauseLivePublishes()
            } else {
                resumeLivePublishesIfShown()
            }
        }
    }
    /// Conduit is in the background, or inactive on an iPhone or iPad (the
    /// app switcher, Control Center, a system alert), where a swipe away
    /// from the switcher asks Conduit to quit while a reply still redraws.
    /// An iPad app on a Mac is inactive whenever another app is in front,
    /// where the reply stays in view, so there only the background counts.
    var sceneHidesLiveRows = false
    /// On a Mac, inactive means another app is in front, where Conduit's
    /// window stays in view. Tests set their own.
    var inactiveSceneStaysInView = ProcessInfo.processInfo.isiOSAppOnMac

    /// The bot whose chat a list of bots is opening, or the room Bots Home
    /// is (`BotZoomArm.roomKey`). The list closes first and the shell routes
    /// the chat then, before it lands, so this tells it a Bot Chat or a room
    /// is coming (it stays in Bots) whatever was open before.
    var botChatOpening: String?
    /// Each open a list of bots marked and hasn't ended, by name: how many
    /// taps, and whether the chat's screen they open on was pushed as the
    /// list closed (`openBotChatFromList`). A tap made while the list is
    /// still closing over an earlier tap's push opens on that screen too.
    var botChatMarks: [String: (taps: Int, pushed: Bool)] = [:]
    /// The name the last mark was made for: only its open covers the chat,
    /// since a newer tap takes the screen from an earlier one still out.
    var botChatLatestMark: String?
    /// The bot whose last open Hermes never answered at its lookup, which
    /// says nothing about the chat (`openBotChatOrShowItsCopy`).
    var botChatLookupUnanswered: String?
    /// The bot whose last open Hermes answered and refused, whatever the
    /// connection did since: no saved copy stands in for that answer.
    var botChatOpenRefused: String?
    /// The transition of the last Bot Chat open whose restore failed for
    /// now (`BotChatOpenOutcome.restoreFailed`).
    var botChatRestoreFailedTransition: UInt64?
    @Published var showModelPicker = false
    /// A model selected on the empty New Conversation composer. It is sent in
    /// session.create rather than switched after creation, which avoids the
    /// old profile default winning the first turn.
    struct NewChatModelDraft: Equatable {
        let id = UUID()
        let owner: ComposerDraftKey
        let model: String
        let provider: String
    }

    var newChatModelDraft: NewChatModelDraft? {
        guard activeSessionId == nil, composerChatOnScreen == .none, farChat == nil else { return nil }
        return composerDraftStore.newChatModels[composerDraftKeyOnScreen]
    }

    var composerModelChoice: NewChatModelDraft? {
        if showsPendingNewChat, let id = widgetLaunchCoordinator.pendingModelDraftID {
            return currentModelDraft(id: id)
        }
        // session.create cleared the previous runtime. Until session.info,
        // only the choice consumed by this exact chat can stand in for it.
        if showsJustCreatedChat, chatRuntimeState.model.isEmpty,
           let choice = shownChat.newChatModelChoice,
           choice.owner.dashboard == activeDashboardID, choice.owner.profile == activeProfile {
            return choice
        }
        return newChatModelDraft
    }

    /// The chat on screen is the live one New Chat just made, not another
    /// dashboard's: its first runtime is the model it was made with.
    var showsJustCreatedChat: Bool {
        guard case .live(let id) = composerChatOnScreen, farChat == nil else { return false }
        return shownChat.newChatOpenedSessionID == id
    }

    // The pending New Chat already covers its empty composer. Look up the
    // exact edit captured by the launch, not a later pick after sign-in.
    func currentModelDraft(id: UUID) -> NewChatModelDraft? {
        let owner = ComposerDraftKey(dashboard: activeDashboardID, profile: activeProfile,
                                     sessionID: ComposerDraftKey.newConversationSessionID)
        guard let draft = composerDraftStore.newChatModels[owner], draft.id == id else { return nil }
        return draft
    }

    // Queued New Chat and saved copies are already on their way to sessions.
    // Don't acknowledge a pick after creation took its snapshot.
    var modelPickLocked: Bool {
        isStartingNewChat || showsPendingNewChat || newSessionCreationsInFlight > 0 || isProfileSwitching
            || (activeSessionId == nil && (composerChatOnScreen != .none || farChat != nil || turnState == .synchronizing))
    }

    @discardableResult
    func stageNewChatModel(_ model: String, provider: String) -> Bool {
        guard activeSessionId == nil, !modelPickLocked else { return false }
        let owner = composerDraftKeyOnScreen
        objectWillChange.send()
        composerDraftStore.newChatModels[owner] = NewChatModelDraft(owner: owner, model: model, provider: provider)
        return true
    }

    func consumeNewChatModel(_ draft: NewChatModelDraft) {
        guard composerDraftStore.newChatModels[draft.owner]?.id == draft.id else { return }
        objectWillChange.send()
        composerDraftStore.newChatModels[draft.owner] = nil
    }
    @Published var showContextSheet = false
    /// The provider quota the context ring and the Context sheet's Plan
    /// limits draw (issue 3847), by the dashboard and profile each was read
    /// for, so a read for one never takes another's place
    /// (AppState+PlanLimits.swift).
    @Published var planLimits: [PlanLimitsOwner: PlanLimitsRead] = [:]
    /// The providers with a model that takes fewer reasoning levels than
    /// Hermes' full ladder, as each dashboard and profile's catalog last
    /// said, for the composer's reasoning menu (AppState+ReasoningLevels.swift).
    @Published var narrowedReasoning: [PlanLimitsOwner: [ProviderInfo]] = [:]
    /// When the read each came from was asked, so an older one landing late
    /// never takes a newer one's place.
    var reasoningLevelsTurns: [PlanLimitsOwner: Int] = [:]
    /// The listed chat whose Usage Details sheet is open (issue 2699),
    /// from any chat list's long-press menu.
    @Published var sessionUsageTarget: SessionSummary?
    @Published var showWorkspaceSheet = false
    @Published var showGatewaySheet = false
    /// `/restart` opened the Gateway sheet: it asks to restart the gateway
    /// as it opens, as its Restart Gateway button does (issue 4292).
    @Published var gatewaySheetAsksRestart = false
    @Published var showAgentsSheet = false
    @Published var showVoiceSheet = false {
        // Talking to Hermes in Voice shares location, when the user chose to.
        didSet { if showVoiceSheet, !oldValue { noteVoiceCallStartedForLocation() } }
    }
    /// Mirrors MainView's Settings sheet item so return-surface decisions can
    /// tell whether Settings owns the surface across a background/foreground cycle.
    @Published var isSettingsSheetPresented = false
    /// A Settings page a link asked for (`conduit://settings/calls`):
    /// MainView opens Settings there and clears it.
    @Published var settingsLinkRequest: ConduitAppLink.SettingsLink?
    /// A Kanban task to show (a Pulse card from its worker): the shell
    /// opens Tasks › Board, and the board opens the task and clears it.
    /// Tasks showing another dashboard's profile in place goes back to
    /// the one the request names, so the board holding the task shows.
    @Published var kanbanTaskOpenRequest: KanbanTaskOpenRequest? {
        didSet {
            if let request = kanbanTaskOpenRequest, let focus = tasksFarProfile,
               focus.dashboardID != request.dashboardID {
                clearTasksFarProfile()
            }
        }
    }
    /// Bumped when something that opens a chat needs Settings out of the
    /// way (a widget's New Chat or Talk); MainView owns the sheet.
    @Published var settingsDismissRequest: UInt64 = 0
    @Published var errorMessage: String? {
        didSet {
            errorMessageWrites &+= 1
            // In the connection timeline, so a return that put an error on
            // screen says so beside the step that failed. Never its text:
            // it can name a chat or quote the server.
            if errorMessage != nil, errorMessage != oldValue {
                noteConnectionStep(ConnectionTimeline.errorShownLabel)
            }
        }
    }
    /// Counts every write to `errorMessage`, the same text again included,
    /// so an open can tell whether it said why it failed (issue 2079).
    private(set) var errorMessageWrites = 0
    /// The error an open's own failure put on the line (`showChatOpenFailure`):
    /// a chat that couldn't be opened, or is no longer there. A chat opening
    /// fine afterwards takes it down (issue 3317).
    var chatOpenFailureShown: String?
    /// The chat that open would have opened, by its ids, when the open
    /// knew them: that chat landing by another way (a return to the app's
    /// own reload) makes the failure old news too. Empty when unknown.
    var chatOpenFailureSessionIDs: Set<String> = []
    /// The open chat's sync error, raised while a room covers the chat. A
    /// room's banner shows `errorMessage`, so a chat that fails to resume
    /// behind it (a return to the app) would put its error in the room
    /// (#1459); it waits here and shows when the room closes back to the chat.
    var chatErrorBehindRoom: String?
    /// What took the place of the room last closed: a chat opening (a
    /// session open) or a new chat, which the shell shows where the room's
    /// screen was rather than dropping back to the list (Group Info's Ask
    /// and Wrap Up landed on Bots Home). Every close sets it, so it never
    /// outlives the close it describes.
    var roomHandedTo: RoomHandoff = .none
    /// The chat on screen's composer requests (`ChatState`, composer).
    var composerPrefillText: String {
        get { shownChat.composerPrefillText }
        set { shownChat.composerPrefillText = newValue }
    }
    var composerPrefillToken: UUID {
        get { shownChat.composerPrefillToken }
        set { shownChat.composerPrefillToken = newValue }
    }
    var composerPrefillDraftKey: ComposerDraftKey? {
        get { shownChat.composerPrefillDraftKey }
        set { shownChat.composerPrefillDraftKey = newValue }
    }
    var composerQuoteRequest: ComposerQuoteRequest? {
        get { shownChat.composerQuoteRequest }
        set { shownChat.composerQuoteRequest = newValue }
    }
    var pendingQuotedReplyJump: QuotedReplyJump? {
        get { shownChat.pendingQuotedReplyJump }
        set { shownChat.pendingQuotedReplyJump = newValue }
    }
    /// A classified sign-in failure awaiting presentation on the login card.
    /// Typed (not a string) so LoginView renders the full presentation —
    /// title, actions, help routing — and delivered as a publisher so the
    /// handoff works even when LoginView is already mounted (onReceive fires
    /// on new emissions and replays the current value on mount). Consumed
    /// once by LoginView; never read by the connected composer banner, so a
    /// sign-in failure cannot resurface stale over a healthy session.
    @Published var pendingLoginFailure: ConnectionFailurePresentation?
    /// A sign-in code link that opened Conduit or was tapped in a chat
    /// (DashboardConnectLink.swift). RootView asks about it in a sheet,
    /// over the sign-in screen or a connected app alike.
    @Published var pendingConnectLink: DashboardConnectLink?
    /// A Link invite that opened Conduit or was tapped in a chat
    /// (RoomLinks.swift). RootView shows who it's from in a sheet, which
    /// asks before linking.
    @Published var pendingRoomLink: RoomLinkURL?
    /// A computer's pairing code that opened Conduit (ComputerPairing.swift):
    /// RootView shows Pair a Computer for it, which asks before sending.
    @Published var pendingComputerPairing: ComputerPairingLink?
    /// Conduit for desktop's code to sign this phone in (ComputerSignIn.swift):
    /// RootView shows Sign In from Your Computer for it.
    @Published var pendingComputerSignIn: ComputerPairingLink?
    /// An invite to a room whose notification was tapped (RoomInvites.swift):
    /// RootView shows its join card.
    @Published var presentedRoomInvite: RoomInvite?
    /// A feed's report whose notification was tapped (AppState+Feeds.swift):
    /// RootView shows it.
    @Published var presentedFeedReport: FeedReportRow? {
        // It covers the chat: closing it reads what's on screen.
        didSet { if oldValue != nil, presentedFeedReport == nil { clearShownChatNotifications() } }
    }
    /// The Live Pages widget's page sheet is open (AppState+LivePagesWidget.swift).
    @Published var livePagesWidgetSheetOpen = false {
        // It covers the chat: closing it reads what's on screen.
        didSet { if oldValue, !livePagesWidgetSheetOpen { clearShownChatNotifications() } }
    }
    /// Unread feed reports across the stores the Inbox reads.
    @Published private(set) var feedsUnreadCount = 0
    /// Those of them that light the Inbox dot, by each feed's own setting.
    @Published private(set) var feedsDotCount = 0
    /// The stores whose feeds were read at least once: until the Inbox's are
    /// all here, no unread count is no word on what's unread.
    @Published private(set) var feedStoresRead: Set<FeedSource> = []
    /// The Inbox's feeds (AppState+Feeds.swift), read by its page and its
    /// background reader alike.
    lazy var feedsList: FeedsListModel = {
        let model = FeedsListModel()
        model.onRowsChange = { [weak self] rows in
            let unread = FeedsListModel.unread(rows)
            if self?.feedsUnreadCount != unread { self?.feedsUnreadCount = unread }
            let dot = FeedsListModel.dotUnread(rows)
            if self?.feedsDotCount != dot { self?.feedsDotCount = dot }
        }
        model.onStoresRead = { [weak self] stores in
            if self?.feedStoresRead != stores { self?.feedStoresRead = stores }
        }
        return model
    }()
    /// An approval in a room hosted elsewhere whose notification was tapped
    /// (RoomApprovals.swift): RootView shows its card.
    @Published var presentedRoomApproval: RoomApproval?
    /// Round 6: the classified failure of the most recent failed connection
    /// attempt (saved-credential reconnect, repair activation, or a failed
    /// explicit connect). Typed — never recovered from user-facing strings —
    /// so Repair Connection can seed its routing from the actual problem.
    /// Cleared by any successful connection, by explicit disconnect, and
    /// when the user starts a manual login (which abandons the prior
    /// failure's repair context).
    @Published var lastConnectionFailure: ConnectionFailure? {
        // Wherever a failure is forgotten (a connect, a sign-out, a
        // dashboard switch), a quiet one goes with it (#1624).
        didSet {
            if lastConnectionFailure == nil {
                quietReconnectFailure = nil
                quietRenewalFailures = 0
            } else if let failure = lastConnectionFailure {
                // A combined dashboard on screen that can't be reached
                // doesn't hold the rest of the group back (issue 3898).
                noteCombinedScreenFailure(failure)
            }
        }
    }
    @Published var showLogin = true {
        didSet {
            // The sign-in surface never keeps a saved copy in memory: after an
            // authentication failure it must not reappear on the next sign-in.
            // (The files stay until sign-out/removal/switch wipes them.)
            if showLogin {
                clearNeedsYouWidget()
                dismissOfflineChatPresentation()
                dismissSavedChatList()
            }
            // Sign-in raised with Conduit off the phone screen (a call from
            // Hermes or the Apple Watch launched it in the background, or
            // only CarPlay shows it): Face ID can't show there, and a locked
            // phone keeps a saved password unreadable. The saved sign-in
            // runs again once Conduit is on screen instead of leaving the
            // user signed out.
            signInWaitsForForeground = showLogin && phoneScreenIsAway()
            // Signed in: a draft shared meanwhile opens now (#812).
            if oldValue, !showLogin, isSceneActive {
                Task { @MainActor [weak self] in self?.pickUpSharedDrafts() }
            }
        }
    }
    /// A sign-in screen came up while Conduit was off the phone screen; the
    /// next return to the screen retries the saved sign-in.
    var signInWaitsForForeground = false
    /// Settings › Saved Dashboards › Ask Which Dashboard at Launch (#1908):
    /// this launch waits on the dashboard list for a tap instead of signing
    /// in to the last dashboard used. It ends when a dashboard is picked or
    /// switched to, when something the launch came for (a notification, a
    /// link, Siri, the car, the Watch, a call) signs in, or when Conduit
    /// comes on screen signed in already.
    var launchAwaitsDashboardChoice = false
    /// How long a launch waits for Conduit's phone screen before it counts
    /// as a launch in the background, which signs in as before. Test seam.
    var launchDashboardChoiceGrace: Duration = .seconds(2)
    /// The grace ran out with no phone screen: the background launch's own
    /// sign-in is under way, or waits for the screen.
    var launchSignsInInBackground = false
    var launchDashboardChoiceTask: Task<Void, Never>?
    /// Whether no phone screen of Conduit is in the foreground: a launch in
    /// the background, or CarPlay alone. Test seam.
    var phoneScreenIsAway: @MainActor () -> Bool = {
        !PhoneScenePresence.isInForeground
    }
    /// The Pulse screen (PulseFeed.swift): its unseen cards for the
    /// button's badge, the chats' messages that have a card (chat id, then
    /// Hermes' message id, to card id), a request to show it, and Pulse's
    /// own chat, which the screen stands in for.
    var pulseUnseen: Int {
        get { shownRuntime.pulseUnseen }
        set { shownRuntime.pulseUnseen = newValue }
    }
    var pulseSources: [String: [Int: Int]] {
        get { shownRuntime.pulseSources }
        set { shownRuntime.pulseSources = newValue }
    }
    @Published var pulseOpenRequest: PulseOpenRequest?
    /// An artifact Places' preview was tapped on: the Artifacts page it
    /// pushes opens it and clears this.
    @Published var artifactOpenRequest: ArtifactOpenRequest?
    /// The open chat's reply speeds while Show reply speed is on
    /// (AppState+ReplySpeeds.swift, read by ReplySpeedReader).
    @Published var openChatReplySpeeds: ReplySpeeds?
    var pulseHomeChatID: String? {
        get { shownRuntime.pulseHomeChatID }
        set { shownRuntime.pulseHomeChatID = newValue }
    }
    /// Hermes scheduled-job Inbox (`HermesInbox.swift`, `AppState+HermesInbox.swift`).
    var hermesInbox: HermesInboxState {
        get { shownRuntime.hermesInbox }
        set { shownRuntime.hermesInbox = newValue }
    }
    /// Inbox feeds show there too, on a Hermes without scheduled-job Inbox.
    var showsInboxScreen: Bool { shownRuntime.hermesInbox.available || offersFeeds }
    /// `unknown`, `available`, or `unsupported`: the shell tells a cold
    /// launch that hasn't asked yet from a server that answered `-32601`.
    var inboxAvailability: HermesInboxState.Availability { shownRuntime.hermesInbox.availability }
    /// The Inbox screen's, which feeds keep too (a Hermes without the
    /// scheduled-job Inbox): the tab and the launch go by this. Until the
    /// plugin has said what it keeps, no Inbox isn't known yet.
    var inboxScreenAvailability: HermesInboxState.Availability {
        if offersFeeds { return .available }
        if inboxAvailability == .unsupported, notifierPlugin.state == .unknown { return .unknown }
        return inboxAvailability
    }
    /// True once the connected server answered `-32601` for `inbox.list`
    /// (an older Hermes without the Inbox).
    var isHermesInboxUnsupported: Bool { shownRuntime.hermesInbox.unsupported }
    var inboxItems: [HermesInboxItem] { shownRuntime.hermesInbox.items }
    var inboxUnreadCount: Int { shownRuntime.hermesInbox.unreadCount }
    var inboxLoaded: Bool { shownRuntime.hermesInbox.loaded }
    var inboxLoadError: String? { shownRuntime.hermesInbox.loadError }
    /// Why the last refresh failed while cached rows still show.
    var inboxRefreshError: String? { shownRuntime.hermesInbox.refreshError }
    var isActiveSessionRunningInboxRun: Bool {
        shownRuntime.hermesInbox.isRunningSession(activeSessionId)
    }
    /// Pulse's chat per dashboard as the last feed named it, kept across
    /// launches: until the feed is read again after a launch or a
    /// reconnect, the Pulse button and the hidden chat go by it. Views read
    /// it through `pulseHomeChat`, so every change goes through
    /// `storePulseHomes`, which tells them.
    lazy var pulseRememberedHomes: [String: String] =
        defaults.dictionary(forKey: Self.pulseHomesKey) as? [String: String] ?? [:]
    /// The profile Pulse runs in per dashboard, as the last feed named it
    /// (`pulseHomeProfile`); none kept for a plugin that names none.
    lazy var pulseRememberedProfiles: [String: String] =
        defaults.dictionary(forKey: Self.pulseProfilesKey) as? [String: String] ?? [:]
    /// The bot whose Bot Chat Do it and Ask open for a Pulse card from no
    /// chat, per dashboard (`pulseDoItBot`); none for a new chat.
    lazy var pulseDoItBots: [String: String] =
        defaults.dictionary(forKey: Self.pulseDoItBotsKey) as? [String: String] ?? [:]

    /// Morning briefs folded on the Pulse screen, per dashboard: each
    /// brief's card id with the cards in it still open when it was folded,
    /// each with when it came (PulseLayout.Brief.isFolded), kept across
    /// launches, so a brief read and folded stays out of the way until it's
    /// opened again or a card in it comes back open. `pulseFoldedBriefsKept`
    /// briefs of each: the one just folded, and the others with the highest
    /// ids, which are the newest: the host numbers cards in the order it
    /// makes them.
    lazy var pulseFoldedBriefs: [String: [String: [String: Double]]] =
        defaults.dictionary(forKey: Self.pulseFoldedBriefsKey) as? [String: [String: [String: Double]]] ?? [:]
    /// Files dropped on the open chat (`ChatState.composerDropRequest`).
    var composerDropRequest: AttachmentDropRequest? {
        get { shownChat.composerDropRequest }
        set { shownChat.composerDropRequest = newValue }
    }
    /// The same for the open group room's composer, kept apart so a chat's
    /// composer never takes a quote meant for a room.
    @Published var roomQuoteRequest: ComposerQuoteRequest?
    /// The open chat's composer focus asks (`ChatState`).
    var composerFocusRequest: ComposerFocusRequest? {
        get { shownChat.composerFocusRequest }
        set { shownChat.composerFocusRequest = newValue }
    }
    @Published var roomDropRequest: AttachmentDropRequest?
    /// Words added to a room's kept draft from outside its composer (a
    /// dictation Retry). The open room's composer adds them to its field.
    @Published var roomDraftAppend: RoomDraftAppend?
    /// A bot to add to the room composer's "To" row (its picture tapped, or
    /// its message replied to). The room composer applies and consumes it.
    @Published var roomRecipientRequest: RoomRecipientRequest?
    /// Words the composer puts back, and sends still checking (`ChatState`).
    var composerRestoreRequests: [ComposerRestoreRequest] {
        get { shownChat.composerRestoreRequests }
        set { shownChat.composerRestoreRequests = newValue }
    }
    var composerSendChecks: [ComposerSendCheck] {
        get { shownChat.composerSendChecks }
        set { shownChat.composerSendChecks = newValue }
    }

    // MARK: - Sending while connecting (AppState+PendingSend.swift)

    /// A message sent before its chat was ready (#417), and the rest of
    /// sending while connecting (`ChatState`).
    var pendingComposerSend: PendingComposerSend? {
        get { shownChat.pendingComposerSend }
        set { shownChat.pendingComposerSend = newValue }
    }
    /// Why a waiting message went back to a draft, and its symbol (`ChatState`).
    var composerNotice: String? {
        get { shownChat.composerNotice }
        set { shownChat.composerNotice = newValue }
    }
    var composerNoticeSystemImage: String {
        get { shownChat.composerNoticeSystemImage }
        set { shownChat.composerNoticeSystemImage = newValue }
    }
    /// A reasoning write is in flight (`ChatState.isWritingReasoningEffort`).
    var isWritingReasoningEffort: Bool {
        get { shownChat.isWritingReasoningEffort }
        set { shownChat.isWritingReasoningEffort = newValue }
    }
    static let composerReturnNoticeSystemImage = "arrow.uturn.backward.circle"
    /// New Chats creating their chat right now: the transcript on screen
    /// until then is the one being left, so the composer doesn't wait on it.
    @Published var newSessionCreationsInFlight = 0
    /// The chat a New Chat of the overlapping run under way followed as it
    /// left it, until the run's last New Chat finishes: only then can a run
    /// that started nothing let go of it. Nil when none of them followed
    /// one, so a follow an open relies on is left alone (issue 2505).
    var newChatRunFollowedIDs: Set<String>?

    // MARK: - Ask Hermes About Screen (AppState+ScreenQuestion.swift)

    /// Screenshots waiting on their chat for the next question sent there.
    @Published var pendingScreenshots: [PendingScreenshot] = []
    /// A screenshot kept while Hermes was unreachable, attached once it
    /// connects.
    var parkedScreenQuestion: ParkedScreenQuestion?
    @Published var parkedScreenQuestionRevision: UInt64 = 0
    /// The one waiter that attaches the parked screenshot once Conduit
    /// settles; it clears itself when it ends.
    var parkedScreenQuestionResumeTask: Task<Void, Never>?
    /// A wake-up found that waiter busy: it takes one more pass.
    var parkedScreenQuestionNeedsAnotherPass = false
    /// When the phone scene last left the foreground: the screenshot
    /// action's recent-chat rule measures from it.
    var lastLeftForegroundAt: Date?
    /// Where the last cold launch, return or reconnect spent its time,
    /// shown in Gateway Diagnostics (#417). Deliberately not @Published:
    /// recording a step must not re-render every AppState observer in the
    /// middle of the very launch it measures. The sheet reads it when shown.
    var connectionTimeline: ConnectionTimeline?
    /// The connections before this one, kept on the phone so a slow or
    /// failed return can be read after the fact, and after a relaunch.
    /// Read from its file the first time it's needed; tests keep no file.
    lazy var connectionHistory: ConnectionTimelineHistory = connectionHistoryStore?.load() ?? ConnectionTimelineHistory()
    var connectionHistoryStore: ConnectionTimelineHistoryStore? =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil ? .shared : nil
    /// When this process started, for the cold launch's timeline: it counts
    /// from there, so its chat ready time is the launch's whole wait. Taken
    /// once (takeLaunchStartForTimeline); tests and a prewarmed process
    /// start none, and a launch in the background clears it (AppDelegate).
    /// Test seam.
    var launchStartForTimeline: Date? = ProcessLaunch.countsForTimeline(ProcessInfo.processInfo.environment)
        ? ProcessLaunch.startedAt : nil
    /// The launch's timeline waits for its first screen ("Screen up").
    var launchTimelineAwaitsScreen = false
    /// The chat socket's drops since launch, under the timeline in
    /// Diagnostics & logs. Not @Published, like the timeline.
    var connectionDrops = ConnectionDropHistory()
    /// When the newest screenshot routed or parked was taken: an older one
    /// superseded by it is dropped.
    var newestScreenQuestionAt: Date?
    /// When the phone scene last came on screen: a screenshot taken a
    /// while after that was taken in Conduit.
    var sceneActiveSince: Date?
    /// `isSceneActive` starts true before any scene event, so a launch
    /// that never reached the foreground does not count as leaving it.
    var sceneHasBeenActive = false

    // MARK: - Capabilities (AppState+HelperModels.swift, AppState+GeminiQwenLive.swift, AppState+GPTLive.swift, AppState+GrokLive.swift, AppState+LocalLive.swift, AppState+Voice.swift, AppState+VoiceConversation.swift)

    var slashCommands: [SlashCommand] {
        get { shownRuntime.slashCommands }
        set { shownRuntime.slashCommands = newValue }
    }
    /// Hermes' argument words for each command (`commands.catalog` `sub`),
    /// by command name: `fast` → normal, fast, ultrafast, …
    var slashSubcommands: [String: [String]] {
        get { shownRuntime.slashSubcommands }
        set { shownRuntime.slashSubcommands = newValue }
    }
    /// The bot on screen's skills, toolsets, tools catalog and MCP servers,
    /// and whose they are (`BotState`).
    var skills: [CapabilitySkill] {
        get { shownBot.skills }
        set { shownBot.skills = newValue }
    }
    var toolsets: [CapabilityToolset] {
        get { shownBot.toolsets }
        set { shownBot.toolsets = newValue }
    }
    var toolCatalog: ToolCatalog {
        get { shownBot.toolCatalog }
        set { shownBot.toolCatalog = newValue }
    }
    var capabilitiesOwner: CapabilitySnapshotOwner? {
        get { shownBot.capabilitiesOwner }
        set { shownBot.capabilitiesOwner = newValue }
    }
    var capabilitiesAreKept: Bool {
        get { shownBot.capabilitiesAreKept }
        set { shownBot.capabilitiesAreKept = newValue }
    }
    var mcpServers: [CapabilityMcpServer] {
        get { shownBot.mcpServers }
        set { shownBot.mcpServers = newValue }
    }
    /// A short summary per finished run of steps: by dashboard and profile
    /// (`toolCatalogKey`), then by the run's first tool call
    /// (AppState+StepSummaries.swift).
    @Published var stepSummaries: [String: [String: String]] = ChatStepSummaries.saved()
    /// Test seam: answers `POST /side-question` in place of the dashboard.
    var stepSummarySender: (([String: Any]) async throws -> [String: Any])?
    /// Runs asked about and not answered yet (`ChatState`).
    var stepSummaryRequested: [ChatStepSummaries.Run: Date] {
        get { shownChat.stepSummaryRequested }
        set { shownChat.stepSummaryRequested = newValue }
    }
    /// The chat on screen's suggestion row, authority queue and session
    /// controls, and what the row asks the composer to do (`ChatState`).
    var predictive: PredictiveStore { shownChat.predictive }
    var authorityQueue: AuthorityQueueStore { shownChat.authorityQueue }
    var sessionControl: SessionControlStore { shownChat.sessionControl }
    var predictiveComposerRequest: PredictiveComposerRequest? {
        get { shownChat.predictiveComposerRequest }
        set { shownChat.predictiveComposerRequest = newValue }
    }
    /// Test seam: answers `POST /predict` in place of the dashboard.
    var predictiveSender: (([String: Any]) async throws -> [String: Any])?
    @Published var voiceCapabilitySnapshot = VoiceCapabilitySnapshot.unavailable
    /// The profile `voiceCapabilitySnapshot` was read for.
    var voiceCapabilityProfile: String?
    /// Read Aloud's gateway stayed through a dropped connection.
    var readAloudGatewayKeptThroughDrop = false
    @Published var isVoiceEnabled = false
    @Published var voiceTranscriptionMode: VoiceTranscriptionMode = .hermes
    /// The active profile's saved choice of who speaks Classic voice
    /// replies; nil is automatic (`voiceSpeechOutput`).
    @Published var voiceSpeechOutputChoice: VoiceSpeechOutput?
    @Published var continuousConversationEnabled = true
    /// "Keep listening when locked" for the active profile.
    @Published var keepVoiceListeningWhenLocked = false
    /// Push to talk in Classic voice (#886), for the active profile.
    @Published var voicePushToTalkEnabled = false
    /// How long a pause ends a turn in Classic voice, for the active profile.
    @Published var voiceTurnPause = VoiceTurnPause.standard
    /// The active profile's own choice for the mic in a chat's
    /// composer (`ChatVoiceButtonAction` raw value); nil follows the app's.
    @Published var chatVoiceButtonOverride: String?
    @Published var appleSpeechAvailability = AppleOnDeviceSpeechTranscriber.currentAvailability()

    var voiceAssistantObserverID: UUID?

    // MARK: Gemini Live voice mode

    /// Presents the Gemini Live sheet. Separate from `showVoiceSheet`: the
    /// two voice modes never run at once.
    @Published var showGeminiLiveSheet = false
    @Published var showQwenLiveSheet = false
    /// A live mode whose provider still needs the user's OK after a call
    /// the phone wasn't showing (CarPlay, the Watch) stopped on it (#827):
    /// the phone asks on its own sheet.
    @Published var liveVoiceConsentRequest: LiveVoiceModeName?

    /// The helper models read in flight. A reader asking meanwhile on the
    /// same profile and Hermes shares it: the Model page and its Helper
    /// models section open together. A save in its profile drops it, so a
    /// read asked after the save isn't answered from before it; another
    /// profile's save (the work watch's) leaves it under way. A reader that leaves
    /// doesn't cancel it: the next one joins it, and the bridge's request
    /// timeout ends one Hermes never answers.
    var helperModelsRead: (profile: String, owner: DashboardRuntimeOwner, task: Task<HelperModelsAnswer, Error>)?

    /// The search the next Gemini Live session uses, resolved when it
    /// starts (automatic asks the host whether it has a search backend).
    var geminiLiveSearchSource: GeminiLiveSearchSource = .google

    /// The profile's persona for the next Gemini Live session.
    var geminiLivePersonality: String?
    /// The host's memory for the next Gemini Live session, read when it
    /// starts so it reflects what Hermes has learned since the last one.
    var geminiLiveMemoryContext: GeminiLiveMemoryContext?

    /// The search the next Qwen Live session uses, resolved when it
    /// starts (automatic asks the host whether it has a search backend).
    var qwenLiveSearchSource: GeminiLiveSearchSource = .none

    /// The profile's persona for the next Qwen Live session.
    var qwenLivePersonality: String?
    /// The host's memory for the next Qwen Live session, read when it
    /// starts so it reflects what Hermes has learned since the last one.
    var qwenLiveMemoryContext: GeminiLiveMemoryContext?
    /// A scheduled run's call answered in Classic (issue 4376): the run's
    /// latest messages, for the first thing said, which goes to a new chat.
    var classicCallRunContext: String?
    /// The run that context came from, while it waits: a switch to a live
    /// mode before the first words takes the run as the call's home again.
    var classicCallRun: VoiceThreadTarget?
    /// That context's bare lines, for a live mode the call switches to.
    var classicCallRunLines: String?
    /// The phone's change cards waiting when the user last sent words; nil
    /// until they first do in this run. Classic voice's yes answers only a
    /// card asked for since (`noteUserWordsSent`).
    var phoneChangesWaitingAtLastWords: Set<String>?
    /// The reminder at a place the user's last spoken words said yes to
    /// before its card had shown the place: a no right after still answers it.
    var phoneChangesHeldForPlace: Set<String> = []
    /// Seam for tests: takes the plugin's turn-surface reports.
    var turnSurfaceSender: (([String: Any]) async throws -> Void)?
    /// Test seam: the plugin's voice message routes (VoiceMessageArrival).
    var voiceMessageRequester: ((_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any])?
    /// Seam for tests: takes the discards of failed sends' reports.
    var turnSurfaceDiscarder: (([String: Any]) async throws -> Void)?
    /// Tests: the pauses before a failed discard is tried again.
    var turnSurfaceDiscardRetryDelays: [Duration]?
    /// What the host holds as on screen for this device (ChatOnScreen.swift).
    var chatOnScreenTracker = ChatOnScreen.Tracker()
    /// Renews the hold while the open chat's turn runs.
    var chatOnScreenRenewal: Task<Void, Never>?
    /// The last on-screen report, which the next one goes after.
    var chatOnScreenLastSend: Task<Void, Never>?
    /// The last chat-open read reported to the host's clear route
    /// (AppState+ChatOnScreen), so each chat-open reports at most once.
    var notificationClearReportKey: String?
    /// Seam for tests: sends a read report (path, body) to the host's clear
    /// route instead of the dashboard bridge.
    var notificationClearReportSender: ((String, [String: Any]) async throws -> Void)?
    /// Seam for tests: observes the cutoff a foreground waiting reconcile was
    /// called with, pinning that callers capture it before their reads.
    var waitingReconcileDeliveredBeforeProbe: ((Date) -> Void)?
    /// When the last hold sent runs out on the host; nil once let go.
    var chatOnScreenHoldEnds: Date?
    /// Seam for tests: takes the on-screen reports (path, body).
    var chatOnScreenSender: ((String, [String: Any]) async throws -> Void)?

    /// Hermes-hosted Gemini Live credentials (the conduit_push plugin), read
    /// through whichever dashboard bridge is current at call time.
    lazy var geminiLiveTokenClient = makeLiveTokenClient(provider: .gemini) { [weak self] in
        self?.voiceCallSpeakerProfile ?? "default"
    }

    lazy var qwenLiveTokenClient = makeLiveTokenClient(provider: .qwen) { [weak self] in
        self?.voiceCallSpeakerProfile ?? "default"
    }

    /// Built on first use only: boundaries that merely check whether Gemini
    /// Live is running must not construct its audio engines.
    var geminiLiveControllerCreated = false
    var qwenLiveControllerCreated = false

    lazy var geminiLiveController = makeDirectLiveController(provider: .gemini)
    lazy var qwenLiveController = makeDirectLiveController(provider: .qwen)

    // MARK: GPT-Live voice mode

    /// Presents the GPT-Live sheet. Separate from the classic and Gemini Live
    /// sheets: no two voice modes run at once.
    @Published var showGPTLiveSheet = false

    /// The persona and memory for the next GPT-Live call, read when it
    /// starts and dropped when it closes.
    var gptLivePersonality: String?
    private(set) var gptLiveMemoryRevision = UUID()
    var gptLiveMemoryContext: GeminiLiveMemoryContext? {
        didSet { gptLiveMemoryRevision = UUID() }
    }

    var currentGPTLiveBriefing: GPTLiveSession.Briefing {
        let parts = gptLiveBriefingParts()
        return (parts.text, parts.closing, gptLiveMemoryRevision)
    }
    fileprivate var gptLiveMemorySetup = UUID()
    private var gptLiveAutomaticMemoryBinding: GPTLiveAutomaticMemoryBinding?
    private var gptLiveMemoryForThisCall = false
    var gptLiveMayRecall: Bool { gptLiveAutomaticMemoryBinding?.mayRecall(self) == true }

    // Pin consent when the new capture is opened, before any waiting UI.
    // Neither Retry on the same sheet nor a WebRTC rejoin comes through here.
    func beginGPTLiveMemoryCall() {
        beginGPTLiveMemorySetup()
        gptLiveMemoryForThisCall = callVoicePreferences.gptLiveMemory == true
    }

    func beginGPTLiveMemorySetup() {
        gptLiveMemorySetup = UUID()
        gptLiveAutomaticMemoryBinding = nil
        gptLiveMemoryContext = nil
    }

    func readGPTLiveMemory(_ binding: GPTLiveAutomaticMemoryBinding) async -> GeminiLiveMemoryContext? {
        guard gptLiveMemoryForThisCall, binding.matchesCall(self) else { return nil }
        return await binding.client.memoryContext()
    }

    func revokeGPTLiveMemory() {
        gptLiveMemoryForThisCall = false
        gptLiveAutomaticMemoryBinding = nil
        gptLiveMemoryContext = nil
        if isGPTLiveActive { gptLiveController.invalidateAutomaticMemory() }
    }

    var gptLiveMemoryLookup: GPTLiveConversationController.AutomaticMemoryLookup {
        { [weak self] query, maxUTF8Bytes, turn, maySend in
            // The gate's refusal is a cancellation, not an empty answer, so
            // the recall's outcome tells them apart (issue 3938).
            guard let state = self, let binding = state.gptLiveAutomaticMemoryBinding,
                  let bridge = binding.recallBridge(state) else { throw CancellationError() }
            let allowed: GPTLiveMemoryCoordinator.Permission = { [weak self, weak bridge] in
                guard let self, let bridge else { return false }
                return maySend() && self.gptLiveAutomaticMemoryBinding === binding
                    && binding.recallBridge(self) === bridge
            }
            let client = GeminiLiveTokenClient(profile: { binding.speakerProfile }) { path, method, body, timeout in
                try await bridge.requestJSON(path: path, method: method, body: body,
                                             timeoutMilliseconds: timeout, readsOnly: true,
                                             retriesDroppedRead: false) {
                    guard allowed() else { throw CancellationError() }
                }
            }
            let text = try await client.recallMemory(
                query: query, maxUTF8Bytes: maxUTF8Bytes,
                turn: turn, providerTimeoutMilliseconds: state.gptLiveAutomaticMemoryTimeoutMilliseconds)
            guard allowed() else { throw CancellationError() }
            return text
        }
    }

    /// Retire pending host reads as well as future automatic lookups. A
    /// dashboard may stay connected after the voice call has ended.
    func invalidateGPTLiveMemorySetup() {
        gptLiveMemoryForThisCall = false
        beginGPTLiveMemorySetup()
    }

    /// Commit the private host text only while the call that asked for it
    /// still owns this setup. Both reads may have outlived a hangup.
    @discardableResult
    func applyGPTLiveHostContext(memory: GeminiLiveMemoryContext?, personality: String?,
                                 binding: GPTLiveAutomaticMemoryBinding) -> Bool {
        guard binding.matchesCall(self) else { return false }
        gptLiveMemoryContext = gptLiveMemoryForThisCall && callVoicePreferences.gptLiveMemory == true ? memory : nil
        gptLiveAutomaticMemoryBinding = gptLiveMemoryContext?.canRecall == true ? binding : nil
        gptLivePersonality = callVoicePreferences.gptLivePersonality == true ? personality : nil
        return true
    }
    /// Whether the next GPT-Live call does its own web lookups ("Look up:")
    /// on the host's search backend, read when it starts.
    var gptLiveWebLookUps = false

    /// What the GPT-Live call under way started on, for its reconnects.
    var gptLiveStartedBilling: GPTLiveBilling?

    /// The active GPT-Live call's configured automatic recall budget (ms).
    var gptLiveAutomaticMemoryTimeoutMilliseconds: Int {
        gptLiveMemoryContext?.automaticRecallTimeoutMilliseconds
            ?? GeminiLiveTokenClient.automaticMemoryProviderTimeoutMilliseconds
    }

    /// The coordinator ceiling for one automatic recall: past the historical
    /// 1.5 s floor and the configured budget plus the transport's 250 ms grace.
    var gptLiveAutomaticMemoryLookupTimeoutSeconds: TimeInterval {
        max(GPTLiveMemoryCoordinator.defaultTimeoutSeconds,
            Double(gptLiveAutomaticMemoryTimeoutMilliseconds) / 1_000 + 0.5)
    }

    /// GPT-Live calls start on the Hermes host (the conduit_push plugin),
    /// through whichever dashboard bridge is current at call time.
    lazy var gptLiveClient = makeGPTLiveClient { [weak self] in
        self?.voiceCallSpeakerProfile ?? "default"
    }

    /// Built on first use only, like Gemini Live's.
    var gptLiveControllerCreated = false

    lazy var gptLiveController: GPTLiveConversationController = {
        gptLiveControllerCreated = true
        let client = gptLiveClient
        // Memory and persona come from the same host routes Gemini Live reads.
        let hostContext = geminiLiveTokenClient
        let controller = GPTLiveConversationController(
            makeSession: { [weak self] recap in
                // A reconnect after a drop (issue 3874) gives the new
                // session the call so far, after the chat it was seeded with.
                let seed = self?.liveVoiceResumeContext
                if let self, self.gptLiveStartedBilling == nil { self.gptLiveStartedBilling = self.gptLiveCallBilling }
                let history = recap.map { VoiceResumeContext.reconnecting(seed: seed, call: $0).gptLiveHistory }
                let session = GPTLiveSession(
                    client: client,
                    history: history ?? seed?.gptLiveHistory ?? [],
                    voice: self?.gptLiveCallVoice,
                    currentBriefing: { [weak self] in
                        self?.currentGPTLiveBriefing ?? (GPTLiveConversationController.briefing(), "", UUID())
                    },
                    // A call Hermes made opens with its brief instead (#449),
                    // spoken first rather than waiting for the user (#544).
                    // A reconnect's session opens with the rejoin note alone.
                    greeting: recap == nil && self?.liveHermesCall == nil ? self?.liveCallStyle.greeting : nil,
                    callOpening: recap == nil && self?.liveHermesCall != nil,
                    // A reconnect's audio waits while the controller keeps
                    // what the user says until it's ready (issue 3874).
                    holdsAudio: recap != nil
                )
                // The session's own setup steps in the call trace (#1611).
                session.onTrace = { LiveCallTrace.shared.note($0) }
                return session
            },
            availability: { [weak self] in
                // A Bot Chat's call speaks as its bot; one the bot can't start
                // (no key for this mode on its profile) runs as the workspace.
                guard let self else { return try await client.availability() }
                self.beginGPTLiveMemorySetup()
                let setup = self.gptLiveMemorySetup
                self.gptLiveStartedBilling = nil
                self.gptLivePersonality = nil
                self.gptLiveWebLookUps = false
                let status = try await self.availabilityAsCallSpeaker({ $0.isAvailable }) {
                    try await client.availability()
                }
                guard status.isAvailable else { return status }
                guard self.gptLiveMemorySetup == setup,
                      let binding = GPTLiveAutomaticMemoryBinding(self) else {
                    throw DashboardTicketBridgeError.answeredAfterSwitch
                }
                // Capture after the bot/workspace availability fallback. Both
                // reads overlap, but neither can change its source mid-flight.
                let wantsPersona = self.callVoicePreferences.gptLivePersonality == true
                let wantsLookUps = (self.callVoicePreferences.geminiLiveSearch ?? .automatic) != .off
                async let memory = self.readGPTLiveMemory(binding)
                async let persona = wantsPersona ? binding.client.personality() : nil
                async let lookUps = wantsLookUps ? binding.client.webSearchAvailable() : false
                let (readMemory, readPersona, readsLookUps) = await (memory, persona, lookUps)
                guard self.applyGPTLiveHostContext(memory: readMemory, personality: readPersona,
                                                   binding: binding) else {
                    throw DashboardTicketBridgeError.answeredAfterSwitch
                }
                await self.prepareVoiceHostTools(for: .gptLive)
                guard binding.matchesCall(self) else { throw DashboardTicketBridgeError.answeredAfterSwitch }
                self.gptLiveWebLookUps = readsLookUps
                return status
            },
            // Fails closed: without the app state, the stored answer decides.
            missingConsent: { [weak self] in self?.requestLiveVoiceConsentIfMissing(.gptLive) ?? LiveVoiceProviderConsent.missing(.gptLive) },
            briefing: { [weak self] in self?.gptLiveBriefing() ?? GPTLiveConversationController.briefing() },
            briefingForDialect: { [weak self] dialect in self?.gptLiveBriefing(dialect: dialect) ?? GPTLiveConversationController.briefing() },
            openingPrompt: { [weak self] in self?.liveHermesCall?.openingTurn ?? self?.liveCallStyle.openingPrompt },
            // A call from Hermes whose model takes neither ask says why it
            // called in Classic voice's words, without the reply (issue 4445).
            openingRecoveryLine: { [weak self] in
                guard let self, let call = self.liveHermesCall else { return nil }
                // Names and the waiting question from the call's own dashboard,
                // which may no longer be the one on screen.
                return self.onCallRuntime {
                    call.spokenBrief(waiting: self.hermesCallWaiting(call), name: self.hermesCallContactName(self.voiceCallSpeakerProfile), readsResult: false)
                }
            },
            speakLine: { await CallLineSpeaker.shared.say($0) },
            supervisor: self.voiceBackgroundJobSupervisor,
            webSearch: hostContext,
            memoryLookup: gptLiveMemoryLookup,
            memoryAllowed: { [weak self] in self?.gptLiveMayRecall == true },
            memoryLookupTimeoutSeconds: { [weak self] in
                self?.gptLiveAutomaticMemoryLookupTimeoutSeconds ?? GPTLiveMemoryCoordinator.defaultTimeoutSeconds
            },
            // The same "End conversation" phrases as the other voice modes.
            endConversationPhrases: { [weak self] in
                guard let self else { return [] }
                return self.loadCallVoicePreferences(profile: self.voiceCallProfile).resolvedSpokenEndConversationPhrases
            }
        )
        // A hands-free goodbye closes the sheet like the Close button.
        controller.onEndConversation = { [weak self] in self?.closeGPTLiveConversation() }
        controller.startsMuted = { [weak self] in self?.consumeLiveCallStartsMuted(for: .gptLive) ?? false }
        controller.traceName = "GPT-Live"
        controller.setBackgroundInactivityGuarded(shouldGuardBackgroundVoiceInactivity)
        controller.apiCallLimit = { [weak self] in
            guard let self else { return nil }
            return GPTLiveAPICallLimit.duration(self.loadCallVoicePreferences(profile: self.voiceCallProfile).gptLiveAPIMaxMinutes)
        }
        return controller
    }()

    // MARK: Grok Live voice mode

    /// Presents the Grok Live sheet. Separate from the other voice sheets:
    /// no two voice modes run at once.
    @Published var showGrokLiveSheet = false

    /// What the next Grok Live call starts with, read when it starts and
    /// dropped when it closes: the host's memory and persona, and the voice
    /// its config names.
    var grokLivePersonality: String?
    var grokLiveMemoryContext: GeminiLiveMemoryContext?
    /// Grok looks things up with xAI's own search, never the host's (#598).
    let grokLiveSearchSource: GeminiLiveSearchSource = .grok
    private var grokLiveVoice: String?

    /// Grok Live's relay socket and status on the Hermes host (the
    /// conduit_push plugin), through whichever dashboard bridge is current
    /// at call time.
    lazy var grokLiveClient = makeGrokLiveClient { [weak self] in
        self?.voiceCallSpeakerProfile ?? "default"
    }

    /// Built on first use only, like Gemini Live's.
    var grokLiveControllerCreated = false

    /// Grok Live runs on Gemini Live's conversation controller: only the
    /// session (xAI's events over the host's relay) differs.
    lazy var grokLiveController: GeminiLiveConversationController = {
        grokLiveControllerCreated = true
        let client = grokLiveClient
        // Memory and persona come from the host routes Gemini Live reads;
        // web search is xAI's own (#598).
        let hostContext = geminiLiveTokenClient
        let audio = makeLiveVoiceAudio(outputSampleRate: GrokLiveProtocol.outputSampleRate)
        let controller = GeminiLiveConversationController(
            makeSession: { [weak self] in
                let search = GeminiLiveSearchSource.grok
                let memory = self?.grokLiveMemoryContext
                // Built a step at a time: one long `+` chain of optionals is
                // slow for the type checker.
                var tail: String = GrokLiveProtocol.grokInstructions(now: Date(), timeZone: .current)
                tail += self?.liveVoiceResumeContext?.instructionBlock ?? ""
                tail += self?.liveHermesCallInstructions(delegation: false) ?? ""
                tail += self?.liveAskedQuestionsInstructions() ?? ""
                tail += self?.liveVoiceThreadInstructions(delegation: false) ?? ""
                tail += self?.phoneVoiceSettingHint(for: .grokLive) ?? ""
                tail += VoiceHostTool.functionToolsFirst(self?.voiceBackgroundJobSupervisor.hostTools ?? [])
                tail += VoiceHostTool.contextBlock(self?.voiceBackgroundJobSupervisor.hostContext ?? "")
                tail += LiveVoiceStyle.askFirstInstructions(on: self?.voiceBackgroundJobSupervisor.asksBeforeSending == true)
                tail += self?.liveCallStyle.instructions ?? ""
                let instructions = GeminiLiveConversationController.instructions(
                    search: search,
                    memory: memory,
                    personality: self?.grokLivePersonality,
                    answerLength: self?.liveCallStyle.answerLength ?? .standard,
                    acknowledgesOnceStarted: true,
                    followedBy: tail
                )
                let session = GrokLiveSession(
                    client: client,
                    instructions: instructions,
                    functions: GeminiLiveToolBridge.declarations(
                        webSearch: false,
                        memoryRecall: memory?.canRecall == true,
                        thread: self?.voiceBackgroundJobSupervisor.liveThread != nil,
                        callback: self?.onCallRuntime { self?.supportsHermesCalls } == true,
                        waitsOn: self?.liveHermesCall?.kind,
                        chats: true,
                        jobApprovals: true
                    ) + VoiceHostTool.declarations(self?.voiceBackgroundJobSupervisor.hostTools ?? []),
                    voice: self?.grokLiveVoice
                )
                session.onTrace = { LiveCallTrace.shared.note($0) }
                return session
            },
            availability: { [weak self] in
                // A Bot Chat's call speaks as its bot; one the bot can't start
                // (no key for this mode on its profile) runs as the workspace.
                guard let self else { throw GrokLiveClientError.socketUnavailable }
                return try await self.availabilityAsCallSpeaker({ _ in true }) { [weak self] in
                    guard let self else { throw GrokLiveClientError.socketUnavailable }
                    let call = self.callVoicePreferences
                    let wantsMemory = call.grokLiveMemory ?? false
                    let wantsPersonality = call.grokLivePersonality ?? false
                    // The host calls run together, as Gemini Live's do.
                    async let memory = wantsMemory ? hostContext.memoryContext() : nil
                    async let personality = wantsPersonality ? hostContext.personality() : nil
                    async let hostTools: Void = self.prepareVoiceHostTools(for: .grokLive)
                    let status = try await client.availability()
                    // The controller shows a thrown reason as it is; Grok Live's
                    // names Grok Live.
                    guard case .available(let model, let voice, _) = status else {
                        throw GrokLiveClientError.unavailable(status)
                    }
                    self.grokLiveMemoryContext = await memory
                    self.grokLivePersonality = await personality
                    await hostTools
                    self.grokLiveVoice = voice
                    return .available(model: model)
                }
            },
            // Fails closed: without the app state, the stored answer decides.
            missingConsent: { [weak self] in self?.requestLiveVoiceConsentIfMissing(.grokLive) ?? LiveVoiceProviderConsent.missing(.grokLive) },
            // xAI has no non-blocking calls: start_job is answered once the
            // job runs, and its outcome follows as a text update.
            tools: GeminiLiveToolBridge(supervisor: self.voiceBackgroundJobSupervisor, webSearch: hostContext, memory: hostContext, holdsJobCalls: false, requestWordsWait: GeminiLiveToolBridge.phoneRequestWordsWait),
            input: audio.input,
            output: audio.output,
            // The same "End conversation" phrases as the other voice modes.
            endConversationPhrases: { [weak self] in
                guard let self else { return [] }
                return self.loadCallVoicePreferences(profile: self.voiceCallProfile).resolvedSpokenEndConversationPhrases
            },
            openingPrompt: { [weak self] in self?.liveHermesCall?.openingTurn ?? self?.liveCallStyle.openingPrompt },
            // xAI streams pieces of words with their spaces in them.
            restoresDroppedSpaces: false
        )
        // A hands-free goodbye closes the sheet like the Close button.
        controller.onEndConversation = { [weak self] in self?.closeGrokLiveConversation() }
        controller.startsMuted = { [weak self] in self?.consumeLiveCallStartsMuted(for: .grokLive) ?? false }
        controller.traceName = "Grok Live"
        controller.setBackgroundInactivityGuarded(shouldGuardBackgroundVoiceInactivity)
        return controller
    }()

    // MARK: Local Live voice mode

    /// Presents the Local Live sheet. Separate from the other voice sheets:
    /// no two voice modes run at once.
    @Published var showLocalLiveSheet = false {
        didSet {
            // Minimised, nobody sees the card a photo request waits on.
            if oldValue, !showLocalLiveSheet { localLivePhotoRequests.hide() }
        }
    }

    /// Whether the host's web lookups were available when the agent-mode
    /// call last checked.
    var localLiveWebLookUps = false
    /// The profile's SOUL.md for the next agent-mode call, read when it
    /// starts and dropped when it closes, as the other live modes' are.
    var localLivePersonality: String?
    /// Counts persona lookups and teardowns, so a lookup that finishes
    /// after its call ended or a newer one started stores nothing.
    var localLivePersonaLookup = 0
    /// Whether the active Local Live backend supports live 1 fps video and
    /// still photos (`video: true` on `/local-live/status`).
    @Published var localLiveVideoSupported = false {
        didSet {
            if !localLiveVideoSupported, localLiveVideoControllerCreated {
                localLiveVideoController.stop()
            }
        }
    }
    @Published var isLocalLiveVideoStreaming = false
    /// The fast model's request for a picture, on the call screen until answered.
    let localLivePhotoRequests = LocalLivePhotoRequests()
    weak var activeLocalLiveSession: LocalLiveSession?
    var localLiveVideoChanges: AnyCancellable?
    var localLiveVideoControllerCreated = false
    lazy var localLiveVideoController: LocalLiveVideoController = {
        localLiveVideoControllerCreated = true
        let video = LocalLiveVideoController()
        video.mayStart = { [weak self] in
            self?.localLiveVideoSupported == true && self?.activeLocalLiveSession?.isReady == true
        }
        video.onStateChanged = { [weak self] active, source, label in
            self?.isLocalLiveVideoStreaming = active
            self?.activeLocalLiveSession?.sendLiveVideoState(active: active, source: source, label: label)
        }
        video.onFrame = { [weak self] jpeg, source in
            self?.activeLocalLiveSession?.sendLiveVideoFrame(jpeg, source: source)
        }
        video.onFreezeSnapshot = { [weak self] image in
            await self?.freezeLocalLiveVideoSnapshot(image)
        }
        return video
    }()

    /// Captures a frozen high-resolution frame from live video, sends it immediately
    /// to the call's Hermes chat with a silent reference prompt, and—only once sent—
    /// pins it on the fast model with a quiet environment note.
    /// A picture request_photo asked for goes the same way, with its own
    /// `prompt`, to the chat its Camera was opened for (`chosen`). `onPinned`
    /// says the fast model was sent it too.
    func freezeLocalLiveVideoSnapshot(
        _ image: UIImage,
        for chosen: VoicePhotoTarget? = nil,
        prompt: String = LocalLiveProtocol.freezeSnapshotPrompt,
        note: String? = "[Call environment: user froze and shared a high-resolution snapshot from live video with Hermes.]",
        onPinned: (() -> Void)? = nil
    ) async -> String? {
        let target = chosen ?? voicePhotoTarget
        let originatingSession = activeLocalLiveSession
        let videoEpoch = target.localVideoGrant
        let couldPin = originatingSession?.takesPhotos == true
        let originatingCallLookup = localLivePersonaLookup
        guard let thread = target.callThread else {
            return AppLocalization.string("The photo goes to the call's chat. Ask for something first, so the call has a chat, then add it.", table: .voice)
        }
        let limit = AttachmentSizeLimit.clampedMegabytes(
            UserDefaults.standard.integer(forKey: AttachmentSizeLimit.preferenceKey)
        )
        let (outcome, frame) = await Task.detached(priority: .userInitiated) {
            (ComposerBar.stageCapturedPhoto(image, limitMegabytes: limit), LiveVoicePhotoFrame.jpeg(from: image))
        }.value
        let photo: Attachment
        switch outcome {
        case .staged(let staged):
            photo = staged
        case .tooLarge(let name):
            return AttachmentSizeLimit.tooLargeMessage(names: [name], megabytes: limit)
        case .failed:
            return AppLocalization.string("Conduit couldn't save the photo. Try again.", table: .voice)
        }
        let isSameOriginatingCall: () -> Bool = {
            self.localLivePersonaLookup == originatingCallLookup
                && self.activeLocalLiveSession === originatingSession
        }
        guard isSameOriginatingCall(),
              activeDashboardID == target.dashboard,
              let current = voiceBackgroundJobSupervisor.liveThread,
              current.isSameConversation(as: thread) else {
            Self.deleteStagedScreenshot(photo)
            return AppLocalization.string("The conversation changed while the photo saved, so it wasn't added. Try again.", table: .voice)
        }
        if current.profile == nil, !isOpenChat(current) {
            _ = await openSession(current.storedSessionID ?? current.runtimeSessionID)
        }
        guard isSameOriginatingCall(),
              liveVoiceCallActiveForTesting ?? isLiveVoiceCallActive,
              activeDashboardID == target.dashboard,
              let now = voiceBackgroundJobSupervisor.liveThread,
              now.isSameConversation(as: thread) else {
            Self.deleteStagedScreenshot(photo)
            return AppLocalization.string("The conversation changed while the photo saved, so it wasn't added. Try again.", table: .voice)
        }
        guard isOpenChat(now), activeSessionId != nil else {
            Self.deleteStagedScreenshot(photo)
            return AppLocalization.string("The photo goes to the chat this conversation is in, and Conduit couldn't open it. Open the chat and try again.", table: .voice)
        }
        let sent = await sendMessage(
            prompt,
            attachments: [photo],
            queued: turnState.isRunning,
            preservesRunningTurn: true
        )
        guard sent else {
            Self.deleteStagedScreenshot(photo)
            return AppLocalization.string("Conduit couldn't save the photo. Try again.", table: .voice)
        }
        guard isSameOriginatingCall() else { return nil }
        guard couldPin, let originatingSession, originatingSession.videoEpoch == videoEpoch, let frame else { return nil }
        // A request's result must describe what reached the socket, not
        // merely what was queued before a settings change.
        let delivered: Bool = await withCheckedContinuation { continuation in
            originatingSession.sendPinnedVideoFrame(frame) { continuation.resume(returning: $0) }
        }
        if delivered, isSameOriginatingCall(), originatingSession.videoEpoch == videoEpoch {
            onPinned?()
            if let note { originatingSession.sendAgentNote(note) }
        }
        return nil
    }

    /// Local Live's relay socket and status on the Hermes host (the
    /// conduit_push plugin), through whichever dashboard bridge is current
    /// at call time.
    lazy var localLiveClient = makeLocalLiveClient { [weak self] in
        self?.voiceCallSpeakerProfile ?? "default"
    }

    /// Built on first use only, like the other live modes'.
    let localLiveCanvas = LocalLiveCanvas()
    var localLiveControllerCreated = false

    /// The chat a Local Live call that started with none made for its
    /// turns, kept for the rest of the call.
    var localLiveOwnChat: VoiceThreadTarget?
    /// The live call's side chat and the long chat it's filed under, once
    /// it has one: kept at hang-up, so a call from that chat within the
    /// hour goes on there (`CallSideChat.Record`).
    var callSideChatInUse: CallSideChat.Record?

    /// A Local Live call's turns, run as Hermes turns in the call's chat.
    lazy var localLiveTurns: LocalLiveTurnRunner = LocalLiveTurnRunner(backend: LocalLiveTurnRunner.Backend(
        resolveChat: { [weak self] in
            guard let self else { throw HermesError.notConnected }
            // A call from Home or Siri has no chat: its first turn makes one,
            // and the rest of the call goes on there. So does a call whose
            // chat was deleted (issue 1797).
            let own = self.localLiveOwnChat
            let call = self.voiceBackgroundJobSupervisor.liveCallID
            let resolved = try await LocalLiveTurnRunner.callChat(
                // A deleted one still names the bot its new chat is made on.
                attached: self.voiceBackgroundJobSupervisor.liveThread ?? self.voiceBackgroundJobSupervisor.deletedLiveThread,
                own: own,
                runtime: { try await self.localLiveChatRuntime($0) },
                create: { asked in
                    // A call from a long chat makes its side chat on that
                    // chat's bot (notifier issue 1247).
                    let profile = asked ?? self.voiceBackgroundJobSupervisor.sideChatHome?.profile
                    // No profile asked is the call's, as of the ask: the
                    // active one, unless the call went on across a switch.
                    let expected = profile ?? self.voiceCallProfile
                    // The client as of the create, not of the turn's start:
                    // a reconnect during the runtime read replaced it.
                    let client = try await self.clientForVoiceRequest(about: .noChat)
                    // The call's request: a switch it goes on across carries it.
                    let created = try await CallRequestScope.$isCallRequest.withValue(true) {
                        try await client.createSession(inProfile: profile ?? self.callProfileOffScreen)
                    }
                    // Made on another profile: never the call's chat on its bot.
                    if let made = created.profile, !Self.profilesMatch(made, expected) {
                        throw HermesError.invalidResponse
                    }
                    // Made while a switch handed the socket on: the client in
                    // use names its profile from here on.
                    self.client?.noteSessionProfile(
                        profile ?? self.callProfileOffScreen ?? self.voiceCallProfile,
                        for: [created.sessionId, created.storedSessionId]
                    )
                    return VoiceThreadTarget(runtimeSessionID: created.sessionId, storedSessionID: created.storedSessionId,
                                             title: "", profile: profile)
                }
            )
            // Not after the call ended meanwhile: a new call has its own.
            if resolved.own != own, self.voiceBackgroundJobSupervisor.liveCallID == call {
                self.localLiveOwnChat = resolved.own
                // Made for a call from a long chat: its side chat; for a
                // scheduled run's call, the call's own chat (issue 4376).
                if let made = resolved.own, self.voiceBackgroundJobSupervisor.sideChatHome != nil {
                    self.keepVoiceCallWithAdoptedChat(made)
                }
            }
            return resolved.chat
        },
        isBusy: { [weak self] chat in
            guard let self else { return false }
            if chat.runtimeID == self.activeSessionId { return self.isBusy }
            let client = try await self.clientForVoiceRequest(about: .session(chat.runtimeID))
            let rows = try await client.activeSessions(inProfile: chat.profile ?? self.callProfileOffScreen)
            return rows.contains { $0.runtimeSessionId == chat.runtimeID && $0.isRunning }
        },
        submit: { [weak self] chat, text in
            guard let self else { throw HermesError.notConnected }
            // Before the on-screen check: the wait for a dropped transport
            // can outlast the chat on screen.
            let waited = try await self.clientForVoiceRequest(about: .session(chat.runtimeID))
            if chat.runtimeID == self.activeSessionId {
                let client = waited
                // On screen it goes through the composer, so the chat shows
                // and streams it like Classic voice's turns.
                var foundBusy = self.isBusy
                if !foundBusy {
                    let stillWanted = self.localLiveTurns.currentTurnCheck()
                    if await self.submitComposerForCall(
                        text: text,
                        onBusy: { foundBusy = true },
                        stillWanted: stillWanted,
                        voiceTurn: true
                    ) {
                        // Admitted behind a turn a restart cut off: the
                        // chat's card holds it until it's discarded.
                        if client.chatIsHeldByLostTurn(chat.runtimeID) {
                            return .notStarted(message: AppLocalization.string("Hermes queued this in the chat. Its reply will appear there."))
                        }
                        return .started(runtimeID: chat.runtimeID)
                    }
                }
                if foundBusy { throw VoiceThreadBusyError() }
                if let thread = self.voiceBackgroundJobSupervisor.liveThread ?? self.localLiveOwnChat { self.noteCallChatIfGone(thread) }
                throw VoiceAudioError.unavailable(self.callRefusalMessageForOpenChat()
                    ?? AppLocalization.string("Hermes could not send this to the chat."))
            }
            // A side chat's first turn carries its chat's latest turns.
            let homeContext = self.voiceBackgroundJobSupervisor.sideChatContext
            let contextHome = self.voiceBackgroundJobSupervisor.sideChatHome
            let ledger = self.voiceBackgroundJobSupervisor.ledgerGeneration
            let sent = chat.runtimeID == self.localLiveOwnChat?.runtimeSessionID
                ? text + self.voiceBackgroundJobSupervisor.takeSideChatContextForTurn() : text
            let reportedOn = self.activeDashboardID
            await self.reportTurnSurface(self.messageTurnSurface(spoken: true), runtimeSessionID: chat.runtimeID, text: sent)?.value
            let outcome: PromptSubmissionOutcome
            // The client as of now: a profile switch during the report
            // handed the socket to a new one, and the call goes on there.
            let client: HermesClient
            do {
                client = try await self.clientForVoiceRequest(about: .session(chat.runtimeID))
                outcome = try await self.sendCallPromptTakingOver(
                    runtimeID: chat.runtimeID, otherSessionIDs: [], profile: chat.profile ?? self.callProfileOffScreen,
                    stillWanted: self.localLiveTurns.currentTurnCheck()
                ) {
                    try await client.sendPrompt(chat.runtimeID, text: sent, surface: AppState.spokenPromptSurface, voiceTurn: true)
                }
            } catch {
                self.discardTurnSurface(runtimeSessionID: chat.runtimeID, text: sent, after: error, reportedOn: reportedOn)
                // Not sent: the next turn carries the home's turns instead.
                // Not after a reset: a later call on the same home never
                // gets a retired call's turns.
                if self.voiceBackgroundJobSupervisor.ledgerGeneration == ledger {
                    self.voiceBackgroundJobSupervisor.putBackSideChatContext(homeContext, from: contextHome)
                }
                throw error
            }
            switch outcome {
            case .accepted where client.chatIsHeldByLostTurn(chat.runtimeID), .queued:
                return .notStarted(message: AppLocalization.string("Hermes queued this in the chat. Its reply will appear there."))
            case .accepted:
                return .started(runtimeID: chat.runtimeID)
            case .steered, .redirected:
                return .notStarted(message: AppLocalization.string("Hermes added this to the reply already running in the chat."))
            }
        },
        redirect: { [weak self] runtimeID, text in
            guard let self else { return .notRunning }
            return try await self.redirectLiveVoiceFollowUp(sessionID: runtimeID, text: text)
        },
        // As in Classic voice: a yes or no to the one card waiting.
        answerWaiting: { [weak self] text in
            await self?.answerWaitingBySpeech(text) ?? false
        },
        respondToApproval: { [weak self] approval, choice, profile in
            guard let self else { return false }
            return (try? await self.respondToApprovalByVoice(approval, choice: choice, profile: profile)) ?? false
        },
        respondToClarify: { [weak self] clarify, questionID, answer, sessionID, profile in
            guard let self else { return nil }
            return try? await self.respondToClarifyByVoice(
                clarify, questionID: questionID, answer: answer, sessionID: sessionID, profile: profile
            )
        }
    ))

    /// Local Live runs on Gemini Live's conversation controller: only the
    /// session (the speech server's events over the host's relay) differs,
    /// and its turns go to Hermes instead of a live model.
    lazy var localLiveController: GeminiLiveConversationController = {
        localLiveControllerCreated = true
        let client = localLiveClient
        let turns = localLiveTurns
        let hostContext = geminiLiveTokenClient
        let tools = GeminiLiveToolBridge(supervisor: self.voiceBackgroundJobSupervisor, webSearch: hostContext, memory: hostContext, holdsJobCalls: false, requestWordsWait: GeminiLiveToolBridge.phoneRequestWordsWait)
        tools.photoRequests = localLivePhotoRequests
        tools.canvasTool = { [weak self] call in
            guard let self, self.callRunsLocalLiveAgent else { return ["error":"Canvas is unavailable."] }
            return await self.localLiveCanvas.handle(call)
        }
        let audio = makeLiveVoiceAudio(outputSampleRate: LocalLiveProtocol.sampleRate)
        let controller = GeminiLiveConversationController(
            makeSession: { [weak self] in
                let session = LocalLiveSession(client: client)
                self?.activeLocalLiveSession = session
                self?.observeLocalLiveVideo(session, client: client)
                session.onTrace = { LiveCallTrace.shared.note($0) }
                // The greeting setting, said by the speech server itself:
                // Hermes isn't asked, so "own words" is a short fixed line.
                session.greeting = { [weak self] in
                    // A call from Hermes opens with why it called instead.
                    guard self?.liveHermesCall == nil else { return nil }
                    return AppState.localLiveSpokenGreeting(self?.liveCallStyle.greeting)
                }
                // The turns follow the newest session: a turn opened on an
                // older one can't be answered on this socket.
                turns.dropTurn()
                session.onTurn = { turnID, text in turns.start(turnID: turnID, text: text) }
                session.onTurnCancel = { turnID in turns.cancel(turnID: turnID) }
                // Live > Local: the host's fast model answers, and its
                // tool calls run here as Grok Live's do. Reconnects also
                // refresh whether poll-settled jobs read their replies (#5189).
                session.agentSetup = { [weak self] in
                    guard let self else { return nil }
                    let setup = self.localLiveAgentSetup()
                    self.syncLiveCallReadsReplies()
                    return setup
                }
                session.onTurnsDropped = { turns.dropTurn() }
                turns.onDelta = { [weak session] turnID, text in session?.sendTurnDelta(turnID, text: text) }
                turns.onDone = { [weak session] turnID in session?.sendTurnDone(turnID) }
                turns.onVisual = { [weak self] markdown in
                    self?.voiceBackgroundJobSupervisor.showOnScreen(
                        title: AppLocalization.string("From Hermes"), markdown: markdown, evenIfHidden: true) != nil
                }
                return session
            },
            availability: { [weak self] in
                // A Bot Chat's call speaks as its bot; one the bot can't start
                // runs as the workspace, matching Gemini, GPT-Live and Grok.
                guard let self else { throw LocalLiveClientError.socketUnavailable }
                return try await self.resolveLocalLiveAvailability(
                    status: { try await client.status() },
                    personality: { await hostContext.personality() },
                    webSearchAvailable: { await hostContext.webSearchAvailable() },
                    prepareHostTools: {
                        async let host: Void = self.prepareVoiceHostTools(for: .localLive)
                        await self.prepareLocalLiveCanvas()
                        await host
                    }
                )
            },
            // Tools run only in agent mode, where the host's fast model calls
            // them; otherwise Hermes does the work in the call's chat. Like
            // Grok's, start_job answers once the job runs and its outcome
            // follows as a text update.
            tools: tools,
            input: audio.input,
            output: audio.output,
            // The same "End conversation" phrases as the other voice modes.
            endConversationPhrases: { [weak self] in
                guard let self else { return [] }
                return self.loadCallVoicePreferences(profile: self.voiceCallProfile).resolvedSpokenEndConversationPhrases
            },
            // A call from Hermes in agent mode: the fast model says why
            // Hermes called, as on the other live modes. Outside agent mode
            // a call from Hermes opens Classic voice instead.
            openingPrompt: { [weak self] in
                guard let self, self.callRunsLocalLiveAgent else { return nil }
                return self.liveHermesCall?.openingTurn
            },
            // The speech server streams pieces of words with their spaces in
            // them: a space put back split every word (Attila, 2026-12-13).
            restoresDroppedSpaces: false
        )
        // A hands-free goodbye closes the sheet like the Close button.
        controller.onEndConversation = { [weak self] in self?.closeLocalLiveConversation() }
        controller.onMicrophoneMuteChanged = { [weak self] muted in
            self?.activeLocalLiveSession?.sendLiveAudioState(muted: muted)
        }
        // Reconcile committed session mode at readiness before pending notices
        // drain, in case the agent setting was toggled mid-handshake (#5189).
        // Also while the call is minimised, when no sheet is there to stop it.
        controller.onPicturesStopped = { [weak self] in
            guard let self, self.localLiveVideoControllerCreated else { return }
            self.localLiveVideoController.stop()
        }
        controller.onSessionReady = { [weak self] in
            guard let self else { return }
            self.syncLiveCallReadsReplies()
            if !self.localLiveController.sessionRunsAgentTurns {
                self.voiceBackgroundJobSupervisor.dropPendingNotices()
            }
            if self.localLiveController.isMicrophoneMuted {
                self.activeLocalLiveSession?.sendLiveAudioState(muted: true)
            }
        }
        controller.startsMuted = { [weak self] in self?.consumeLiveCallStartsMuted(for: .localLive) ?? false }
        controller.traceName = "Local Live"
        controller.setBackgroundInactivityGuarded(shouldGuardBackgroundVoiceInactivity)
        return controller
    }()

    lazy var voiceConversationController: VoiceConversationController = {
        let controller = VoiceConversationController(
            capture: self.voiceConversationAudio.capture,
            playback: self.voiceConversationAudio.playback,
            // With echo cancelled, Hermes' own voice can't reach the
            // microphone on any route: the speaker behaves like a headset.
            routePolicyProvider: { [audio = self.voiceConversationAudio] in
                audio.cancelsEcho ? .fullDuplex : VoiceBargeInRoutePolicy.current()
            },
            submit: { [weak self] transcript in
                guard let self else { return false }
                return await self.submitVoiceTranscript(transcript)
            },
            interrupt: { [weak self] in
                guard let self else { return false }
                return await self.interruptForVoice()
            },
            steer: { [weak self] text in
                guard let self else { return .failed }
                return await self.steerForVoice(text)
            },
            queuesBehindRunningTurn: { [weak self] in self?.voiceWordsQueueBehindRunningTurn ?? false },
            onEndConversation: { [weak self] in
                self?.closeVoiceConversation()
            },
            backgroundJobs: self.voiceBackgroundJobSupervisor,
            // Push to talk needs the phone's voice screen in front of the user:
            // CarPlay and a call from Hermes stay hands-free.
            pushToTalkSurfaceAvailable: { [weak self] in
                guard let self else { return false }
                return self.isSceneActive && self.showVoiceSheet
                    && !self.isCarPlayVoiceSurfaceActive && !self.isNativeHermesCallAnswered
            },
            // A refused transcript says why, as the live modes do.
            submitRefusal: { [weak self] in self?.callRefusalMessageForOpenChat() },
            onUseChanged: { [weak self] in
                // At once: another call may begin before the task below runs.
                self?.forgetPausedClassicCall()
                Task { @MainActor [weak self] in self?.syncHermesCallPresence() }
            }
        )
        controller.traceName = "Classic voice"
        controller.traceCancelsEcho = { [audio = self.voiceConversationAudio] in audio.cancelsEcho }
        return controller
    }()
    /// Classic voice audio: the default capture and playback, or one
    /// echo-cancelling engine when speaker talk-over is on, chosen for each
    /// conversation.
    lazy var voiceConversationAudio = VoiceConversationAudioSelector(
        wantsEchoCancellation: { [weak self] in self?.usesEchoCancellingVoiceAudio ?? false },
        standardCapture: AVAudioCaptureService(),
        standardPlayback: AVSpeechPlaybackService(),
        makeEchoCancelling: { EchoCancellingLiveVoiceAudio(outputSampleRate: GeminiLiveProtocol.outputSampleRate) }
    )
    /// Background jobs started from Voice (issue #163): each job is an
    /// ordinary Hermes session created on the current client, and its
    /// finished result is handed back to the Voice conversation.
    lazy var voiceBackgroundJobSupervisor: VoiceBackgroundJobSupervisor = {
        let supervisor = VoiceBackgroundJobSupervisor(backend: VoiceBackgroundJobBackend(
            createSession: { [weak self] targetProfile, callsModel in
                guard let self else { throw HermesError.notConnected }
                let client = try await self.clientForVoiceRequest(about: .noChat)
                if let targetProfile {
                    // A job on another profile or bot runs on that profile's
                    // own model: this profile's voice-job model is not its.
                    // A call's own job on that profile (a Watch call's, or a
                    // Bot Chat call's on its bot) uses its voice-job model, as
                    // the call's relay jobs do (#1564).
                    var options: (model: String?, provider: String?, reasoningEffort: String?) = (nil, nil, nil)
                    if callsModel {
                        options = self.watchCallJobSession(self.loadVoiceProfilePreferences(profile: targetProfile), profile: targetProfile)
                    }
                    // The call's request: a switch it goes on across carries it.
                    let created = try await CallRequestScope.$isCallRequest.withValue(true) {
                        try await client.createSession(
                            model: options.model,
                            provider: options.provider,
                            reasoningEffort: options.reasoningEffort,
                            inProfile: targetProfile
                        )
                    }
                    if let returnedProfile = created.profile, !self.profilesMatch(returnedProfile, targetProfile) {
                        throw HermesError.invalidResponse
                    }
                    return (created.sessionId, created.storedSessionId, targetProfile)
                }
                // Same model/provider as a composer-created chat, and the
                // same refusal when Hermes lands it in another profile. A
                // call that went on across a switch makes them on its own
                // profile, whose model the runtime shown isn't.
                let profile = self.voiceCallProfile
                let offScreen = self.callProfileOffScreen
                // Voice jobs can run on their own (faster) model and
                // reasoning level, chosen in Voice settings.
                let options = self.loadCallVoicePreferences(profile: profile).voiceJobSessionOptions(
                    runtimeModel: offScreen == nil ? self.runtime.model : "",
                    runtimeProvider: offScreen == nil ? self.runtime.provider : ""
                )
                let created = try await CallRequestScope.$isCallRequest.withValue(true) {
                    try await client.createSession(
                        model: options.model,
                        provider: options.provider,
                        reasoningEffort: options.reasoningEffort,
                        inProfile: offScreen
                    )
                }
                if let returnedProfile = created.profile, !self.profilesMatch(returnedProfile, profile) {
                    throw HermesError.invalidResponse
                }
                return (created.sessionId, created.storedSessionId, profile)
            },
            setTitle: { [weak self] sessionID, title in
                guard let client = try? await self?.clientForVoiceRequest(about: .session(sessionID)) else { return }
                try? await client.setSessionTitle(sessionID, title: title)
            },
            keepInRegistry: { [weak self] targetProfile, sessionID, title, instructions, fromWatch, callChat, endedWith, call in
                self?.keepVoiceJobInRegistry(profile: targetProfile, sessionID: sessionID, title: title,
                                             instructions: instructions, fromWatch: fromWatch, callChat: callChat,
                                             endedWith: endedWith, call: call)
            },
            sendToCallWorkstream: { [weak self] thread, request in
                await self?.sendCallRequestToWorkstream(thread, request)
            },
            callLeftChat: { [weak self] profile, chat, call in
                self?.voiceCallLeftChat(profile: profile, chat: chat, call: call)
            },
            callLeftSideChat: { [weak self] in self?.keepCallSideChatAtHangUp() },
            activeProfile: { [weak self] in self?.voiceCallProfile },
            submit: { [weak self] sessionID, text in
                guard let self else { throw HermesError.notConnected }
                let client = try await self.clientForVoiceRequest(about: .session(sessionID))
                _ = try await client.sendPrompt(sessionID, text: text, surface: AppState.spokenPromptSurface, voiceTurn: true)
            },
            reportTurnSurface: { [weak self] sessionID, text, fromWatch in
                guard let self else { return { _ in } }
                // The call's dashboard, whose plugin takes the report: a
                // call off it goes on there (a discard then waits for none).
                let reportedOn = self.voiceCallDashboardID
                let surface = TurnSurface.voiceJob(fromWatch: fromWatch, carPlay: self.isCarPlayVoiceSurfaceActive)
                await self.onCallRuntime { self.reportTurnSurface(surface, runtimeSessionID: sessionID, text: text) }?.value
                return { [weak self] error in
                    self?.discardTurnSurface(runtimeSessionID: sessionID, text: text, after: error, reportedOn: reportedOn)
                }
            },
            cancel: { [weak self] sessionID in
                guard let self else { throw HermesError.notConnected }
                let client = try await self.clientForVoiceRequest(about: .session(sessionID))
                // A job in the open chat: its turn is noted as any cancel there is.
                // Never with the call off its dashboard: the open chat is another Hermes'.
                let open = self.callDashboardOffScreen != nil ? nil
                    : self.activeSessionId.flatMap { self.eventBelongsToActiveSession(sessionID) ? $0 : nil }
                let noteBeforeCancel = open.map { self.voiceCancelNote(in: $0) }
                let wasRunning = self.isBusy
                if let open { self.noteRunningTurnBeforeCancel(in: open) }
                let noteWrite = open.flatMap { self.voiceCancelNoteWrites[$0] }
                do {
                    // A job of a call that went on across a switch is on the call's profile.
                    let stopped = try await client.cancel(sessionID, profile: client.sessionProfile(for: sessionID) ?? self.presentationProfile(for: sessionID))
                    if let open { self.noteVoiceStoppedTurn(sessionId: open, generation: stopped, wasRunning: wasRunning, ifStill: noteWrite) }
                } catch {
                    if let open, let noteBeforeCancel {
                        self.restoreVoiceCancelNote(in: open, to: noteBeforeCancel, ifStill: noteWrite)
                    }
                    throw error
                }
            },
            liveSessions: { [weak self] targetProfile in
                guard let self else { throw HermesError.notConnected }
                let client = try await self.clientForVoiceRequest()
                return try await client.activeSessions(inProfile: targetProfile ?? self.callProfileOffScreen)
            },
            sessionRunning: { [weak self] sessionID, targetProfile in
                guard let self else { throw HermesError.notConnected }
                let client = try await self.clientForVoiceRequest(about: .session(sessionID))
                return try await client.sessionRunning(sessionID, profile: targetProfile ?? self.callProfileOffScreen)
            },
            resolveProfile: { [weak self] spokenName in
                // Among the call's own dashboard's profiles and bots.
                self?.onCallRuntime { self?.voiceJobProfileTarget(named: spokenName) } ?? .unknown
            },
            threadIsBusy: { [weak self] thread in
                await self?.liveVoiceThreadIsBusy(thread) ?? false
            },
            resolveThreadRuntime: { [weak self] thread in
                guard let self else { throw HermesError.notConnected }
                return try await self.liveVoiceThreadRuntime(thread)
            },
            submitThreadTurn: { [weak self] thread, runtimeID, text in
                guard let self else { throw HermesError.notConnected }
                return try await self.submitLiveVoiceThreadTurn(thread, runtimeID: runtimeID, text: text)
            },
            redirect: { [weak self] sessionID, text in
                guard let self else { throw HermesError.notConnected }
                return try await self.redirectLiveVoiceFollowUp(sessionID: sessionID, text: text)
            },
            steer: { [weak self] sessionID, text in
                guard let self else { throw HermesError.notConnected }
                return try await self.steerLiveVoiceFollowUp(sessionID: sessionID, text: text)
            },
            latestThreadReply: { [weak self] thread in
                await self?.latestLiveVoiceThreadReply(thread) ?? .failed
            },
            threadOwnsSession: { [weak self] thread, sessionID in
                guard let self else { return thread.owns(sessionID: sessionID) }
                return self.knownSessionIDs(for: sessionID).union([sessionID]).contains { thread.owns(sessionID: $0) }
            },
            latestThreadPrompt: { [weak self] thread in
                guard let self, self.isOpenChat(thread),
                      let message = Self.liveVoiceUnansweredPrompt(in: self.messages) else { return nil }
                return Self.liveVoiceTypedPrompt(message)
            },
            isBotChat: { [weak self] thread in
                guard let self else { return false }
                return [thread.runtimeSessionID, thread.storedSessionID ?? ""]
                    .contains { !$0.isEmpty && self.botConversationProfile(for: $0) != nil }
            },
            isClassicCallChat: { [weak self] thread in
                guard let self else { return false }
                return self.isOpenChat(thread) && self.voiceConversationController.isConversationInUse
            },
            threadAwaitsSeveralPrompts: { [weak self] thread in
                guard let self, self.isOpenChat(thread) else { return false }
                let afterReply = self.messages.lastIndex(where: { $0.isAssistantReply }).map { $0 + 1 } ?? self.messages.startIndex
                return self.messages[afterReply...].filter { $0.role == .user && !$0.isSteer }.count > 1
            },
            saveLedger: { [weak self] saved in
                self?.saveVoiceJobLedger(saved)
            },
            ledgerKey: { [weak self] in self?.voiceJobLedgerKey },
            openThreadMessages: { [weak self] thread in
                guard let self, self.isOpenChat(thread) else { return nil }
                return self.messages
            },
            searchChats: { [weak self] query, profile in
                guard let self else { throw HermesError.notConnected }
                return try await self.searchChatsForVoice(query, profile: profile ?? self.callProfileOffScreen)
            },
            readChat: { [weak self] sessionID, profile in
                guard let self else { throw HermesError.notConnected }
                return try await self.readChatForVoice(sessionID, profile: profile ?? self.callProfileOffScreen)
            },
            respondToApproval: { [weak self] approval, choice, profile in
                guard let self else { throw HermesError.notConnected }
                return try await self.respondToApprovalByVoice(approval, choice: choice, profile: profile ?? self.callProfileOffScreen)
            },
            respondToClarify: { [weak self] clarify, questionID, answer, sessionID, profile in
                guard let self else { throw HermesError.notConnected }
                return try await self.respondToClarifyByVoice(
                    clarify, questionID: questionID, answer: answer, sessionID: sessionID, profile: profile ?? self.callProfileOffScreen
                )
            }
        ))
        supervisor.callbacks = self.makeHermesCallbackBackend()
        supervisor.respondToCallChatQuestion = { [weak self] clarify, questionID, answer, sessionID, profile in
            guard let self else { throw HermesError.notConnected }
            return try await self.respondToClarifyByVoice(
                clarify, questionID: questionID, answer: answer, sessionID: sessionID, profile: profile ?? self.callProfileOffScreen, requireReceipt: true
            )
        }
        supervisor.callDecisions = VoiceCallDecisions(
            waitsOn: { [weak self] in self?.hermesCallWaitsOn },
            approve: { [weak self] choice in await self?.answerHermesCallApproval(choice: choice) ?? .failed },
            answer: { [weak self] answer in await self?.answerHermesCallQuestion(answer) ?? .failed }
        )
        supervisor.onNoticePending = { [weak self] in
            guard let self else { return }
            if self.isQwenLiveActive {
                self.qwenLiveController.deliverPendingJobUpdates()
            } else if self.isGeminiLiveActive {
                self.geminiLiveController.deliverPendingJobUpdates()
            } else if self.isGPTLiveActive {
                self.gptLiveController.deliverPendingJobUpdates()
            } else if self.isGrokLiveActive {
                self.grokLiveController.deliverPendingJobUpdates()
            } else if self.isLocalLiveActive {
                // Live > Local puts the host's fast model on the front, so a
                // job's result is news to the call and goes out as one of its
                // turns, as in the other live modes. A call that hands each
                // utterance to Hermes drops it instead: Hermes' reply is the
                // call's own turn, and a notice would be said twice.
                //
                // A call with no ready connection yet has no mode to read:
                // while the microphone permission and the handshake are
                // pending, it keeps the notice for the connection to come
                // rather than spending it on a drop it can't take back.
                let controller = self.localLiveController
                switch LocalLiveNoticeHandling.forCall(
                    runsAgentTurns: controller.sessionRunsAgentTurns,
                    sessionIsReady: controller.sessionIsReady,
                    configuredAgent: self.callRunsLocalLiveAgent
                ) {
                case .deliverAsUpdate:
                    controller.deliverPendingJobUpdates()
                case .drop:
                    self.voiceBackgroundJobSupervisor.dropPendingNotices()
                }
            } else {
                self.voiceConversationController.deliverPendingBackgroundJobNoticeIfIdle()
            }
        }
        supervisor.liveCallTranscript = { [weak self] in
            guard let self else { return nil }
            if self.isQwenLiveActive { return self.qwenLiveController.transcript }
            if self.isGeminiLiveActive { return self.geminiLiveController.transcript }
            if self.isGPTLiveActive { return self.gptLiveController.transcript }
            if self.isGrokLiveActive { return self.grokLiveController.transcript }
            if self.isLocalLiveActive { return self.localLiveController.transcript }
            return nil
        }
        supervisor.liveCallScreenIsVisible = { [weak self] in
            guard let self else { return false }
            return self.isSceneActive && (self.showQwenLiveSheet || self.showGeminiLiveSheet || self.showGrokLiveSheet || self.showLocalLiveSheet)
        }
        supervisor.openChat = { [weak self] match in
            self?.openChatFromLiveCall(match.sessionID) ?? false
        }
        supervisor.onScreenCardShown = { [weak self] card in
            guard let self, let recorder = self.voiceCallRecorder else { return }
            self.captureVoiceCall()
            recorder.screen(card)
            self.checkpointVoiceCall(recorder)
        }
        supervisor.onCallChatAdopted = { [weak self] thread in
            self?.keepVoiceCallWithAdoptedChat(thread)
        }
        supervisor.onThreadTurnStarted = { [weak self] job, thread in
            guard let self, let recorder = self.voiceCallRecorder else { return }
            self.captureVoiceCall()
            recorder.note(Self.voiceThreadTurnNote(job, thread: thread))
            self.checkpointVoiceCall(recorder)
        }
        supervisor.onJobStoredSessionLearned = { [weak self] runtimeID, storedID in
            guard let self else { return }
            self.learnVoiceSessionAlias(runtimeID: runtimeID, storedID: storedID)
            // Filed under Voice Jobs by its durable id too, wherever the
            // runtime was filed.
            for (key, tags) in self.voiceSessionTagsByKey {
                if let tag = tags[runtimeID] { self.voiceSessionTagsByKey[key]?[storedID] = tag }
            }
            // And kept that way: the badge list and the call's tag write at
            // its end carry the durable id as well.
            let job = self.voiceBackgroundJobSupervisor.jobs.first { $0.runtimeSessionID == runtimeID }
            guard job?.isThreadTurn != true else { return }
            self.rememberVoiceJobSessions([storedID], profile: job?.profile)
            if let recorder = self.voiceCallRecorder, recorder.jobSessionIDs.contains(runtimeID) {
                recorder.jobSessionIDs.append(storedID)
            }
        }
        supervisor.onJobSessionCreated = { [weak self] sessionIDs in
            guard let self else { return }
            if sessionIDs.count == 2 { self.learnVoiceSessionAlias(runtimeID: sessionIDs[0], storedID: sessionIDs[1]) }
            if let job = self.voiceBackgroundJobSupervisor.jobs.first(where: { job in sessionIDs.contains { job.owns(sessionID: $0) } }),
               let targetProfile = job.profile, targetProfile != self.voiceCallProfile {
                // A job on another profile is that profile's chat: badged
                // there, and noted in the call. Voice tags live in the
                // calling profile's history, so it carries none.
                self.rememberVoiceJobSessions(sessionIDs, profile: targetProfile)
                // Made while a switch handed the socket on: the client in
                // use names the job's profile too.
                self.client?.noteSessionProfile(targetProfile, for: sessionIDs)
                if let recorder = self.voiceCallRecorder {
                    self.captureVoiceCall()
                    recorder.note(AppLocalization.string("Started a background job on \(job.profileLabel ?? targetProfile): \(job.title)."))
                }
                return
            }
            // The call's own profile, which a call that went on across a
            // switch has left: a job made there while the switch handed the
            // socket on still names it on the client in use.
            if let callProfile = self.callProfileOffScreen {
                self.client?.noteSessionProfile(callProfile, for: sessionIDs)
            }
            self.rememberVoiceJobSessions(sessionIDs, profile: self.voiceCallProfile)
            // Filed under Voice Jobs on every device, with the call (or the
            // classic voice chat) it came from.
            if let recorder = self.voiceCallRecorder,
               let job = self.voiceBackgroundJobSupervisor.jobs.first(where: { job in sessionIDs.contains { job.owns(sessionID: $0) } }) {
                self.captureVoiceCall()
                recorder.note(Self.voiceJobStartedNote(job))
            }
            // A job while the classic Voice sheet is up is that chat's.
            let closing = self.closingVoiceCallUntil.map { Date() < $0 } == true && !self.showVoiceSheet ? self.closingVoiceCallRecorder : nil
            if let recorder = self.voiceCallRecorder ?? closing {
                // Nothing reaches the host while the call runs: the job is
                // tagged with the call's row once the call ends, and kept
                // with its queued save meanwhile. Here it shows under Voice
                // Jobs at once.
                recorder.jobSessionIDs += sessionIDs
                if recorder === self.voiceCallRecorder {
                    self.checkpointVoiceCall(recorder)
                } else {
                    var outbox = VoiceTranscriptOutbox.load(from: self.defaults)
                    outbox.addJobs(sessionIDs, toCall: recorder.callID)
                    outbox.store(in: self.defaults)
                }
                let key = self.voiceHistoryKey(profile: recorder.profile)
                // A call kept with its chat files its jobs under the chat.
                let parentID = recorder.sessionID ?? recorder.chatID
                for id in sessionIDs where !id.isEmpty {
                    self.voiceSessionTagsByKey[key, default: [:]][id] = VoiceSessionTag(
                        kind: .job, parentID: parentID, parentTitle: self.voiceJobParentTitle(parentID)
                    )
                }
            } else {
                let parentID = self.showVoiceSheet ? self.activeSessionId : nil
                self.tagVoiceSessions(sessionIDs, kind: .job, parentID: parentID, parentTitle: self.voiceJobParentTitle(parentID))
            }
            self.voiceJobSessionListRefreshTask?.cancel()
            self.voiceJobSessionListRefreshTask = Task { [weak self] in
                await self?.loadSessions(forceRefresh: true)
            }
        }
        // Its chats are the call's dashboard's: a chat deleted on another
        // combined dashboard under the same id isn't the call's.
        supervisor.callDashboard = { [weak self] in
            self.map { Self.dashboardPreferenceBucket($0.callChatsDashboardID) } ?? ""
        }
        self.scheduleVoiceJobLedgerRestore()
        return supervisor
    }()
    @Published var suspendedVoiceConversation: SuspendedVoiceConversation?
    /// One-shot intent for the Voice sheet's auto-listen on fresh
    /// presentation. Armed only by `openVoiceConversation` and consumed
    /// exactly once (by the sheet, or by the `.active` edge for a sheet that
    /// appeared off screen), so a restored suspended conversation can
    /// never hot-start the microphone when SwiftUI recreates the sheet's
    /// view identity. Lifecycle suspension and every destructive Voice
    /// boundary disarm it.
    var voiceSheetShouldAutoListen = false

    /// The profile the voice conversation controller's current session was
    /// opened for. Close-time mute persistence is keyed on this rather than
    /// on session liveness alone: an audio interruption or any boundary that
    /// stops the controller must still let a same-profile Close persist the
    /// user's mute, while a Close arriving after a profile flip (the sheet's
    /// deferred `onDismiss`) must not write the outgoing profile's mute into
    /// the now-active profile's blob.
    var voiceControllerSessionProfile: String?

    // MARK: - Wake phrase (#174) (AppState+WakePhrase.swift)

    /// Device-local wake phrase bindings, keyed by dashboard and profile.
    lazy var wakeConfiguration = WakeConfigurationStore(defaults: defaults)
    lazy var wakeWordService = AppleSpeechWakeWordService()
    lazy var wakeLifecycle = WakeLifecycleCoordinator(service: wakeWordService)
    /// The store is not observable: this publish is what re-renders Voice
    /// settings and wakes the lifecycle (via objectWillChange) after a
    /// wake setting changes.
    @Published var wakeSettingsRevision: UInt64 = 0
    /// Why foreground wake listening last stopped or could not start.
    @Published var wakeListeningFailure: String?
    /// Voice launches between a wake/Siri request and the sheet appearing:
    /// the listener must stay off across a profile switch in that gap.
    var voiceLaunchesInFlight = 0
    var lastAppliedWakeSnapshot: WakeLifecycleSnapshot?
    var wakeObservations: [AnyCancellable] = []
    /// What moves the app icon's number (AppState+AppIconBadge.swift).
    var appIconBadgeUpdates: AnyCancellable?
    var appIconBadgeRefresh: Task<Void, Never>?
    /// The number last set, so an unchanged count isn't set again.
    var appIconBadgeShown: Int?
    var isWakeRefreshScheduled = false
    /// Cached `WakeRoutePolicy.currentRouteIsCarPlay()`: reading the audio
    /// route is too costly for every publish, so it refreshes only on route
    /// changes.
    var isWakeRouteCarPlay = false
    /// Cached `isOtherAudioPlaying`: another app's music or podcast pauses
    /// wake unless the user keeps it listening over other audio. Refreshed
    /// by `wakeOtherAudioMonitor`, the silence hint, and right before arming.
    var isWakeOtherAudioPlaying = false
    /// Wake is waiting for another app's audio to stop (shown in Voice
    /// settings).
    @Published var isWakePausedForOtherAudio = false
    /// Polls other apps' audio while wake is armed or waiting for it.
    /// AVAudioSession's silence hint reaches only an app with an active
    /// session, so it cannot tell a paused listener when the audio stops.
    var wakeOtherAudioMonitor: Task<Void, Never>?
    var wakeOtherAudioPollInterval: Duration = .seconds(2)
    /// Seam for tests.
    var wakeOtherAudioProbe: () -> Bool = { WakeRoutePolicy.isOtherAudioPlaying() }

    /// Whether the CarPlay scene currently presents the shared Voice
    /// conversation. Pure surface bookkeeping: CarPlay is another Voice
    /// presentation surface over the same runtime, never a second owner.
    @Published var isCarPlayVoiceSurfaceActive = false

    /// Manual per-message read aloud for completed assistant responses.
    /// TTS-only: independent of the voice conversation and of STT.
    lazy var messageReadAloudController = MessageReadAloudController(
        reportError: { [weak self] message in
            self?.readAloudFailed(message)
        }
    )
    /// The bridge instance the read aloud gateway was built against. The
    /// gateway captures its bridge at init, so a gateway outliving its bridge
    /// (disconnect, re-login, bridge rotation) is dead and must be rebuilt
    /// rather than kept.
    var readAloudGatewayBridge: DashboardTicketBridge?
    /// The room bot whose profile read aloud last spoke as, and the profile
    /// that was active then. Kept while that profile stays active, so a
    /// capability refresh doesn't cut off a bot mid-message.
    var readAloudSpeaker: (profile: String, activeProfile: String)?
    /// Test-only seam: builds the read aloud gateway for a profile instead
    /// of `makeVoiceGateway`, so which profile a read speaks as can be
    /// checked without opening a socket.
    var readAloudGatewayFactoryForTesting: ((String) -> VoiceGatewayService?)?

    /// Test-only seam: stands in for `isLiveVoiceCallActive` in the voice
    /// Camera's live-call path, which needs a running call's controller.
    var liveVoiceCallActiveForTesting: Bool?

    /// Test-only seam: when set, the voice capability refresh requests
    /// through it instead of the dashboard bridge, keeping
    /// `refreshVoiceCapabilities` hermetic in tests. Mirrors the
    /// `installVoiceCapabilityStateForTesting` precedent.
    var voiceCapabilityRequesterForTesting: VoiceConfigurationRequesting?
    /// Test-only seam: runs once a voice start's capability refresh ends,
    /// so a test can change the chat in that await (issue 2797).
    var voiceStartRefreshEndedForTesting: (@MainActor () -> Void)?
    /// Test-only seam: answers the open chat's usage read a new call's
    /// side chat check sends (`callWantsSideChat`), so a test can answer
    /// within or past its wait and change the chat meanwhile (issue 3808).
    var openChatUsageForTesting: (@MainActor () async -> SessionUsageReadout?)?
    /// Test-only seam: answers the home chat's usage read a resumed call's
    /// side chat check sends (`resumedCallWantsSideChat`), so a test can
    /// answer within or past its wait and change things meanwhile (issue 3916).
    var chatUsageForTesting: (@MainActor (VoiceThreadTarget) async -> SessionUsageReadout?)?
    /// Test-only seam: answers the live-row read that names a call's chat
    /// when the device has no stored id for it (`hostStoredChatID`).
    var hostStoredChatIDForTesting: (@MainActor (VoiceThreadTarget, String?, HermesClient?) async -> String?)?

    // MARK: - Cron

    /// The bot on screen's scheduled jobs and their run history
    /// (`BotState`).
    var cronJobs: [CronJob] {
        get { shownBot.cronJobs }
        set { shownBot.cronJobs = newValue }
    }
    var cronRuns: [CronRun] {
        get { shownBot.cronRuns }
        set { shownBot.cronRuns = newValue }
    }
    var cronRunsJobID: String? {
        get { shownBot.cronRunsJobID }
        set { shownBot.cronRunsJobID = newValue }
    }
    var cronRunsLoaded: Bool {
        get { shownBot.cronRunsLoaded }
        set { shownBot.cronRunsLoaded = newValue }
    }
    var cronRunsFailure: String? {
        get { shownBot.cronRunsFailure }
        set { shownBot.cronRunsFailure = newValue }
    }
    var cronJobsLoading: Bool {
        get { shownBot.cronJobsLoading }
        set { shownBot.cronJobsLoading = newValue }
    }
    var cronJobActionID: String? {
        get { shownBot.cronJobActionID }
        set { shownBot.cronJobActionID = newValue }
    }
    var cronNotificationsChangingJobID: String? {
        get { shownBot.cronNotificationsChangingJobID }
        set { shownBot.cronNotificationsChangingJobID = newValue }
    }
    lazy var cronNotificationsClient = CronNotificationsClient(request: { [weak self] path, method, body in
        guard let bridge = self?.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
        return try await bridge.requestJSON(path: path, method: method, body: body)
    })
    /// Which sources' replies notify (Settings > Notifications, #115).
    lazy var replySourcesClient = ReplySourcesClient(request: { [weak self] path, method, body in
        guard let bridge = self?.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
        return try await bridge.requestJSON(path: path, method: method, body: body)
    })

    // MARK: - Lifecycle coordination

    /// Catalog rows `session.resume` answered 4007 for during an automatic
    /// resume, per dashboard and profile, for this app run. The catalog can
    /// keep listing a conversation the gateway no longer resumes; without
    /// this, the retry after a failed fresh-chat create would select and
    /// probe the same dead rows again.
    var deadResumeRowIDs: [String: Set<String>] = [:]
    /// The chat on screen's open reconcile (`ChatState.reconciliation`).
    var reconciliation: Reconciliation? {
        get { shownChat.reconciliation }
        set { shownChat.reconciliation = newValue }
    }
    var activeClientEpoch: UUID {
        get { shownRuntime.clientEpoch }
        set { shownRuntime.clientEpoch = newValue }
    }
    var responseHapticConclusionTask: Task<Void, Never>?
    var responseHaptics = ResponseHapticState()
    /// Replies that ended in the open chat, for its screen to say with
    /// VoiceOver (ChatAnnouncements.swift).
    let finishedReplies = PassthroughSubject<FinishedReply, Never>()
    /// The requests VoiceOver was told of, by id: Hermes sends one again.
    var announcedWaits: Set<String> = []
    /// Says a card that waits, ahead of what VoiceOver is saying; false when
    /// nobody was there to hear it. Tests listen here.
    var sayInChat: @MainActor (String) -> Bool = { ChatAnnouncement.post($0, first: true) }
    /// The card errors and refusals said and still showing, by what they're of.
    var saidErrors: [String: String] = [:]
    /// The Inbox report on screen that says its own Read Aloud failures
    /// (feedReadAloudID).
    var shownFeedReadAloudID: String?
    /// The replies already told of, by row: Hermes can repeat a completion.
    var toldReplies: Set<String> = []
    var scenePhaseTask: Task<Void, Never>?
    var scenePhaseAttemptID: UUID?
    /// Keeps the chat socket answering Hermes' pings for a short while
    /// off screen, so a quick switch to another app comes back to the same
    /// connection (notifier #296).
    var backgroundConnectionGrace = BackgroundConnectionGrace()
    /// The first seconds back on screen: a reconnect that finishes in that
    /// time doesn't show "Reconnecting…" over the saved chat. Long enough
    /// for a sign-in refresh, a ticket and the socket over a slow remote
    /// link; a message sent meanwhile ends it, so its wait is explained
    /// (#1624).
    @Published var isReturningQuietly = false
    var quietReturnTask: Task<Void, Never>?
    /// Armed only by a real .background phase. Ordinary inactive → active
    /// transitions (Control Center, incoming-call banner) must not be treated
    /// as reopening the app, so they never arm the preferred return surface.
    var hasEnteredBackgroundScenePhase = false
    var hasRequestedColdLaunchReturnSurface = false
    /// Presentation watermark for the preferred return surface: how far
    /// through `preferredReturnSurfaceRequest` MainView has consumed, kept
    /// here (not in view state) so it survives MainView teardown on sign-out.
    var consumedReturnSurfaceRequest: UInt64 = 0
    var deferredReturnSurfaceRequest: UInt64?
    var explicitSessionOpenTask: Task<Bool, Never>?
    var explicitSessionOpenRequestID: UUID?
    /// The chat the list covered, already noted as left when it did
    /// (noteChatLeft): it isn't left again until it shows (issue 4390).
    var chatLeftForList: String?
    /// The chat the list closed over for another chat's open
    /// (dismissSidebarDrawer(opening:)): it isn't read as seen until it
    /// shows again, or the open has had chatListHoldSeconds to land
    /// (issue 4390).
    var chatListClosedForOpen: String? {
        didSet {
            if chatListClosedForOpen == nil {
                chatListClosedForOpenUntil = nil
                chatListHoldOwner = nil
            }
        }
    }
    var chatListClosedForOpenUntil: Date?
    /// The Bot Chat open that holds the chat the list closed over, when one
    /// does (beginOpeningBotChat): only its own end hands the chat back, so
    /// an older open's late cleanup can't release a newer open's hold
    /// (issue 4405). Nil for any other open, whose end releases it.
    var chatListHoldOwner: String?
    /// Counts the holds dismissSidebarDrawer(opening:) makes: an open's late
    /// cleanup passes the one it closed the list for, so it can't hand back
    /// a newer open's hold on the same chat (issue 4405).
    var chatListHoldID = 0
    /// Another profile's New Chat between its switch and its create.
    var chatListSwitchingOpens = 0
    static let chatListHoldSeconds: TimeInterval = 20
    /// A New Chat or a Bot Chat still on its way keeps the hold past its
    /// chatListHoldSeconds: it hasn't failed, only taken long (issue 4405).
    /// Read from what is in flight, not from the marks a shell clears once
    /// it has placed the chat: a create (a folder's too), another profile's
    /// switch before one, a Bot Chat's open until it ends, a far one's flight.
    var chatListHoldOpenPending: Bool {
        isStartingNewChat || newSessionCreationsInFlight > 0 || chatListSwitchingOpens > 0
            || botChatOpening != nil || !botChatMarks.isEmpty || !botChatOpenFlights.isEmpty
    }
    /// Whether the chat on screen is still the one the list closed over for
    /// an open on its way.
    var chatListHoldsChatOnScreen: Bool {
        guard let held = chatListClosedForOpen, held == activeSessionId,
              let until = chatListClosedForOpenUntil else { return false }
        return until > chatReadStateNow() || chatListHoldOpenPending
    }
    /// The open the list closed for won't land (it failed, or nothing was
    /// started): the chat it closed over shows again. `owner`: a Bot Chat
    /// open's, which releases only the hold it owns; any other open releases
    /// only one no Bot Chat owns. `hold`: the chatListHoldID the open closed
    /// the list with, when it settles after an await.
    func releaseChatListHold(owner: String? = nil, hold: Int? = nil) {
        guard chatListClosedForOpen == activeSessionId else { return }
        if let hold, hold != chatListHoldID { return }
        guard chatListHoldOwner == owner else { return }
        chatListClosedForOpen = nil
        // It shows from here on, so leaving it counts again (noteChatLeft).
        if chatLeftForList == activeSessionId { chatLeftForList = nil }
    }
    /// The open the list closed over this chat for has had its
    /// chatListHoldSeconds, and none is still on its way: the chat counts as
    /// showing again.
    func chatListHoldExpired(for sessionID: String) -> Bool {
        guard chatListClosedForOpen == sessionID, let until = chatListClosedForOpenUntil else { return false }
        return until <= chatReadStateNow() && !chatListHoldOpenPending
    }
    var activeAutomaticChatResumeWork: ChatResumeAutomaticWorkToken?
    var chatViewportSnapshotProvider: (
        id: UUID,
        capture: @MainActor () -> ChatRenderedViewportSnapshot?
    )?

    var chatViewportTransition: ChatViewportTransition?
    /// The chat a navigation still on its way opens, where its route knows
    /// it before the chat on screen is replaced: the chat view hides the
    /// chat it leaves until then (`chatScreenAwaitsAnotherChat`, issue 4354).
    /// Published, so the view redraws as it comes and goes.
    @Published var chatScreenOpening: ChatScreenOpening?
    var activeNotificationOpenAttemptID: UUID?
    /// A notification route's latest attempt that ended still owning the
    /// open: its tap and `chatNavigationGeneration` then. A navigation since
    /// (Back, a chat the user opened) is newer than the route (issue 3587).
    var lastNotificationOpenAttempt: (target: ConduitNotificationTarget, navigation: UInt64)?
    /// The attempt under way and `chatNavigationGeneration` as it began.
    var notificationOpenAttemptStart: (id: UUID, navigation: UInt64)?
    /// A route closed the room's screen itself (closeRoomSurface in its
    /// scope): the pop that follows is the route's, not the user's, so
    /// `noteChatScreenLeft` lets it pass once (issue 3621).
    var routeClosesChatScreen = false
    var activeAutomaticSyncOperation: AutomaticSyncOperation?
    var activeAutomaticReconnectOperation: AutomaticReconnectOperation?
    var reconnectTask: ChatResumeReconnectCancellation?
    let reconnectScheduler: ChatResumeReconnectScheduler
    let reconnectExecutor: ChatResumeReconnectExecutor?
    let chatResumeLifecycleOperations: ChatResumeLifecycleOperations
    let groupChatOperations: GroupChatLifecycleOperations
    /// The session-composer draft store. Lives ABOVE the room/session
    /// viewport swap (RootView replaces ChatView wholesale while a room is
    /// open), so a typed draft survives navigating to a room and back — a
    /// per-view store would be destroyed by the very navigation the save
    /// is meant to survive. It keeps them between runs too (issue 4311).
    let composerDraftStore = AppState.makeDefaultComposerDraftStore()
    /// Composer drafts and stars shared with this profile's other devices
    /// (`SharedChatSync`): a debounced upload and the merge's task.
    var sharedChatSyncTask: Task<Void, Never>?
    var sharedChatSyncDebounce: Duration = .seconds(2)
    /// One chat-sync request at a time; a trigger that comes meanwhile gets
    /// one more round after it, so an old answer can't land after a newer clear.
    var sharedChatSyncRunning = false
    var sharedChatSyncAgain = false
    /// Coalesces presentation-cache flushes during streaming so we
    /// don't serialize and write UserDefaults on every WebSocket frame.
    var presentationCacheFlushTask: Task<Void, Never>?
    /// Session-list refresh after a Voice background job creates its chat.
    var voiceJobSessionListRefreshTask: Task<Void, Never>?
    /// The saved ledger this run took back (M5b), the only one it saves into.
    var voiceJobLedgerRestoredKey: String?
    /// Monotonic fence for deferred presentation-cache writes. Bumped when
    /// the active profile identity changes so a coalesced flush scheduled
    /// under one profile can never land in another profile's namespace.
    var presentationCacheProfileEpoch = 0
    /// Injectable stand-in for the debounce sleep. Defaults to wall-clock
    /// `Task.sleep`; deterministic tests park a pending flush mid-flight
    /// through this seam instead of racing its timing.
    let presentationCacheDebounceSuspension: @Sendable (
        Duration
    ) async throws -> Void

    var restoredPendingDecisionCardsAwaitingConfirmation: PendingDecisionRestorationGuard?
    /// Timestamp of the last successful coalesced cache flush; used to
    /// enforce a maximum 5-second interval even during continuous streaming.
    var lastPresentationCacheFlushDate: Date?
    /// Hermes currently starts its automatic title task against the launch
    /// profile's database. Keep a small, one-per-session recovery task for a
    /// secondary profile, then stand down as soon as Hermes has written one.
    let sessionTitleRecoveryTracker = SessionTitleRecoveryTracker()
    let sessionRenameOperationsOverride: SessionRenameOperation.Operations?
    let sessionCatalogLoaderOverride: ((Bool) async throws -> [SessionSummary])?
    /// Test seam mirroring `sessionCatalogLoader`: overrides the dashboard
    /// `/api/profiles` fetch inside `loadProfiles()` so success, failure, and
    /// late-response ordering can be modeled without a live WebKit bridge.
    let profileDiscoveryLoaderOverride: (@MainActor () async throws -> [String: Any])?
    /// Published because `isRecoveringConnection` reads it.
    @Published var reconnectAttempts = 0
    /// Whether the UI scene is active. Backgrounded scene updates must
    /// complete within ~10s of wall clock before the watchdog kills the app
    /// (0x8BADF00D), so reconnect work is deferred while this is false.
    /// Deliberately true at init: launches head toward active, and blocking
    /// the cold-start restore on the first scene-phase event would regress
    /// startup. `.inactive` is treated like `.background` on purpose — it
    /// immediately precedes backgrounding on home-press, and a socket that
    /// dies under a system overlay is recovered by the `.active` scene task.
    var isSceneActive = true {
        // Off screen (the app leaving, CarPlay or the Watch taking over): a
        // reply that lands now pushes.
        didSet {
            if oldValue != isSceneActive {
                sceneLifecycleGeneration &+= 1
                updateChatOnScreen()
            }
        }
    }
    /// Bumped on every scene-active transition. A background read captures it
    /// and refuses to publish across one: a foreground return owns the
    /// conversation again, even when no rows have moved yet.
    private(set) var sceneLifecycleGeneration: UInt64 = 0
    /// Shortcut sends running now (Send to Hermes, and Siri's "Ask ‹chat›",
    /// which runs it), and the Pulse widget's buttons (issue 2190). A
    /// shortcut runs with Conduit in the background or not running at all,
    /// so while one runs it may reconnect on its own, as a call does, and
    /// only for the time of the run (#2164).
    var shortcutSendsRunning = 0
    /// A connect a run started, let finish after the run ended. Cut off at
    /// its next step it would leave Conduit "connecting" with nothing
    /// running, which only the phone coming on screen repairs, and every
    /// later run would wait on it in vain.
    var shortcutConnectHeld = false
    var owedPostConnectBootstrap: OwedPostConnectBootstrap?
    var connectedAt: Date? {
        get { shownRuntime.connectedAt }
        set { shownRuntime.connectedAt = newValue }
    }
    var sessionCatalogCache: SessionCatalogCache {
        get { shownRuntime.sessionCatalogCache }
        set { shownRuntime.sessionCatalogCache = newValue }
    }
    /// Counts catalog reads as they start, so the slow read a chat sync left
    /// for later can tell that a newer read began while it was paging.
    var catalogReadSequence: UInt64 {
        get { shownRuntime.catalogReadSequence }
        set { shownRuntime.catalogReadSequence = newValue }
    }
    /// The full catalog read under way, for a read asked for meanwhile to
    /// join rather than send its own (CatalogReadInFlight).
    var catalogReadInFlight: CatalogReadInFlight? {
        get { shownRuntime.catalogReadInFlight }
        set { shownRuntime.catalogReadInFlight = newValue }
    }
    /// The chat list's newest page going out, for a newest-page read asked
    /// for meanwhile to take its answer rather than send the same requests
    /// (NewestCatalogPageRead, issue 2604).
    var newestCatalogPageRead: NewestCatalogPageRead? {
        get { shownRuntime.newestCatalogPageRead }
        set { shownRuntime.newestCatalogPageRead = newValue }
    }
    /// Ticket for each read that replaces the published list wholesale
    /// (`loadSessions` and a chat sync), taken when the read starts, and
    /// the newest ticket whose answer is listed. Reads overlap (a reconnect,
    /// a return to the list, a pull to refresh), and an older answer that
    /// lands after a newer one would put back a list from before it (#786).
    var sessionListReadTicket: UInt64 {
        get { shownRuntime.sessionListReadTicket }
        set { shownRuntime.sessionListReadTicket = newValue }
    }
    var sessionListListedTicket: UInt64 {
        get { shownRuntime.sessionListListedTicket }
        set { shownRuntime.sessionListListedTicket = newValue }
    }
    /// Whether the listing that holds `sessionListListedTicket` took its
    /// cron rows from the catalog cache: a gateway listing fills none, so a
    /// later relist from the cache doesn't replace its rows (issue 2763).
    var sessionListListedCronFromCache: Bool {
        get { shownRuntime.sessionListListedCronFromCache }
        set { shownRuntime.sessionListListedCronFromCache = newValue }
    }
    /// The catalog read that returning to the list starts, and whether
    /// another return asked for one while it ran.
    var leaveCatalogRefreshTask: Task<Void, Never>? {
        get { shownRuntime.leaveCatalogRefreshTask }
        set { shownRuntime.leaveCatalogRefreshTask = newValue }
    }
    var leaveCatalogRefreshPending: Bool {
        get { shownRuntime.leaveCatalogRefreshPending }
        set { shownRuntime.leaveCatalogRefreshPending = newValue }
    }
    var leaveCatalogRefreshReportsFailure: Bool {
        get { shownRuntime.leaveCatalogRefreshReportsFailure }
        set { shownRuntime.leaveCatalogRefreshReportsFailure = newValue }
    }
    /// The coalesced read serves a `sessions.changed`: if it fails, the
    /// change stays pending (issue 2294).
    var leaveCatalogRefreshReadsChange: Bool {
        get { shownRuntime.leaveCatalogRefreshReadsChange }
        set { shownRuntime.leaveCatalogRefreshReadsChange = newValue }
    }
    /// One chat on two devices (ChatSync.swift): when the list reads the
    /// catalog on its own, the open chat's registry checks, and the newest
    /// `session.active_list` snapshot they share, so the open chat reuses
    /// the list's poll instead of asking again.
    var chatListCatalogFreshness: ChatListCatalogFreshness {
        get { shownRuntime.chatListCatalogFreshness }
        set { shownRuntime.chatListCatalogFreshness = newValue }
    }
    var openChatSync = OpenChatSync()
    /// The open Bot Chat's stored tail owed to a `sessions.changed`.
    var botChatTailRead = BotChatTailRead()
    /// Hermes' `sessions.changed` waiting for its catalog read, and the
    /// wait for one held back by the quiet-read wait (5 s, up to 60 s).
    var catalogChangeSignal: CatalogChangeSignal {
        get { shownRuntime.catalogChangeSignal }
        set { shownRuntime.catalogChangeSignal = newValue }
    }
    var catalogChangeReadTask: Task<Void, Never>? {
        get { shownRuntime.catalogChangeReadTask }
        set { shownRuntime.catalogChangeReadTask = newValue }
    }
    /// The registry read before reading rows a catalog read found moved.
    var openChatCatalogCheck: Task<Void, Never>?
    /// The stored-row read for the message of a turn another device
    /// started in the open chat (issue 3553).
    var turnElsewhereMessageRead: Task<Void, Never>?
    /// Which read that is, so a send stands down only the one that was
    /// waiting when it went (issue 4014).
    var turnElsewhereMessageReadID: UUID?
    /// The chat whose running turn another device started and whose
    /// message isn't drawn here yet: set as the turn starts, cleared once
    /// the message is drawn or this device sends in that chat. Outlives the
    /// read (a host with no bounded tail never draws it while the turn
    /// runs), so a completion never takes the turn before's rows for its
    /// own (issue 4430).
    var turnElsewhereMessageMissingIn: String?
    /// The turn that read waits on has ended since it began: a stand-down
    /// hands it over to the read at the chat's next idle moment instead of
    /// dropping it (issue 4011).
    var turnElsewhereReadTurnEnded = false
    /// The same read for each kept chat, by its state: a newer turn's read
    /// takes over, so an older one never draws a later turn's message.
    var keptTurnElsewhereReads: [ObjectIdentifier: UUID] = [:]
    var latestActiveList: (rows: [LiveSessionStatus], profile: String, client: ObjectIdentifier, at: Date)? {
        get { shownRuntime.latestActiveList }
        set { shownRuntime.latestActiveList = newValue }
    }
    var openChatSyncRead: Task<Void, Never>?
    /// A turn that ended in the gateway while a reconciliation or a refresh
    /// of the open chat ran: its newest rows are read once neither runs,
    /// since that one may have read the chat before the reply was stored.
    var heldTurnEndRead: String?
    /// The held read's chat, by every id the catalog knew it by when it
    /// was held.
    var heldTurnEndReadChatIDs: Set<String> = []
    /// Why the notification route's last attempt failed, and which tap's
    /// route said it, kept while another attempt is still due: the chat that
    /// opens on the retry should not have been told, in the meantime, that it
    /// is gone or that it could not be restored (#1919). The tap is kept so a
    /// route that was replaced meanwhile never wears this one's words, and
    /// the viewport transition of its latest attempt, so a chat the user
    /// opened since never wears them either.
    var notificationRouteFailure: NotificationRouteFailure?
    var openChatSyncReadID: UUID?
    /// The clock of those checks; tests move it.
    var chatSyncNow: @MainActor () -> Date = { Date() }
    /// The clock read-state observation reads; tests move it, so a switch a
    /// simulator drags out can't age out a pending write the test pins.
    var chatReadStateNow: @MainActor () -> Date = { Date() }
    /// Low Power Mode and Low Data Mode, which stretch every poll
    /// (PowerPolicy.swift); tests set them.
    var deviceConditions: @MainActor () -> DeviceConditions = { DeviceConditionsMonitor.shared.current }
    /// The jitter after a failed poll, in 0..<1; tests pin it.
    var pollJitter: @MainActor () -> Double = { Double.random(in: 0..<1) }
    /// The reconnect's jitter, in 0..<1; tests pin it.
    var reconnectJitter: @MainActor () -> Double = { Double.random(in: 0..<1) }
    /// Whether the dashboard answers at all, asked before a backed-off
    /// reconnect while Conduit is on screen. Nil skips it: tests that
    /// supply a reconnect executor have no gateway to ask, unless they set
    /// one.
    var gatewayReadinessProbe: (@MainActor (String) async -> Bool)?
    /// The app's one path monitor, followed for reconnects and the chat
    /// socket's check (`networkPathChanged`).
    private var deviceConditionsSubscription: AnyCancellable?
    var lastPathGeneration = 0
    /// When a path change last restarted the reconnect from its first step.
    var lastPathReconnectAt: Date?
    /// Bumped when a scheduled reconnect is canceled (Connection Repair, a
    /// sign-out), so a cycle waiting on its readiness probe doesn't go on.
    var reconnectCycleGeneration = 0
    /// The Chats list's poll pace, the sleep a return to the app or a tap
    /// cuts short, and a count of catalog reads that changed the list.
    var chatListPollPacer: ChatListPollPacer {
        get { shownRuntime.chatListPollPacer }
        set { shownRuntime.chatListPollPacer = newValue }
    }
    let chatListPollSleep = WakeableSleep()
    /// Published so a project's page beside the open chat reads its own
    /// list again when the catalog changes (issue 1454). A change also
    /// wakes the list's poll from a long wait, so a turn that started or
    /// ended elsewhere (its messages move the catalog, which a gateway's
    /// `sessions.changed` reads at once) shows Running or stops without
    /// waiting out the backoff (issue 851).
    var chatListCatalogGeneration: Int {
        get { shownRuntime.chatListCatalogGeneration }
        set {
            shownRuntime.chatListCatalogGeneration = newValue
            guard actingOnRuntimeOnScreen else { return }
            // Any wait past 4 s: a later step, or the first one stretched
            // by Low Power or Low Data Mode.
            let wait = PollCadence.stretched(chatListPollPacer.backoff.interval, by: deviceConditions())
            if wait > PollCadence.chatListSteps[0] { chatListPollSleep.wake() }
        }
    }
    /// The chat New Chat (or a project's new chat) just made here. Hermes
    /// lists a chat only once its first message is stored, so until then
    /// every catalog read would drop the row the create put in, and a list
    /// beside the open chat wouldn't show it (issue 1454). The lists keep
    /// it while it is the open chat and the catalog doesn't list it.
    var newChatAwaitingListing: NewChatAwaitingListing? {
        get { shownRuntime.newChatAwaitingListing }
        set { shownRuntime.newChatAwaitingListing = newValue }
    }
    /// Fences optional approval-queue reads across re-entrant MainActor
    /// awaits. A late response must not populate a replacement conversation.
    var pendingApprovalsRequestGeneration: UInt64 = 0
    let sessionPresentationCache: SessionPresentationCache
    let offlineChatCache: OfflineChatCacheStore
    let sessionYoloStore: SessionYoloStore
    var conversationIdentityIndex: ConversationIdentityIndex { shownRuntime.conversationIdentityIndex }
    var sessionYoloWriteRevision: UInt64 = 0
    var sessionYoloWriteRevisions: [ChatScrollSessionKey: UInt64] = [:]
    /// Sessions whose user-initiated YOLO write is awaiting its RPC, tracked
    /// by reference count so overlapping writes for the same session each own
    /// an independent registration. The override store is only updated after
    /// the gateway accepts, so readers (notably the resume re-assert) must not
    /// treat the store as current while any write is in flight.
    var inFlightSessionYoloWriteCounts: [ChatScrollSessionKey: Int] = [:]
    /// The last session-level `yolo` the gateway itself reported, distinct
    /// from `runtime.yolo`, which also folds in the profile floor and the
    /// stored override.
    var lastReportedSessionYolo: Bool?
    /// The chat ids that report came from, so a mode picked in another chat
    /// before its own snapshot lands never resolves from this one's flag.
    var lastReportedSessionYoloSessionIDs: Set<String> = []
    /// Orders the approval modes the chat takes: a read takes its place
    /// when it's sent, a write's answer or Settings' save when it lands.
    /// A read answering behind a later one never puts the older mode back,
    /// and an earlier read never stops a later one
    /// (AppState+YoloAndReasoning.swift).
    var approvalModeOrder = 0
    /// The place of the mode the chat shows now.
    var approvalModeShownOrder = 0

    // MARK: - Saved chat list (AppState+ChatList.swift)

    /// The reader has scrolled up off the chat's newest row (the scroller
    /// says so as it starts and stops following it): a long chat's oldest
    /// pages stay while they may be reading them.
    var chatReaderIsUpInOlderRows = false

    // MARK: - Persistence (AppState+Persistence.swift, AppState+PinSync.swift, AppState+Notices.swift, AppState+Voice.swift)

    let defaults: UserDefaults
    /// Each profile's Voice preferences as last decoded, beside the stored
    /// bytes they came from (`loadVoiceProfilePreferences`).
    var decodedVoicePreferences: [String: (data: Data, preferences: VoiceProfilePreferences)] = [:]
    var watchMemoryStart = WatchMemoryStart()
    lazy var watchMemoryOutbox = WatchMemoryOutbox(self)
    let activeSessionTitlesByProfileKey = "conduit.activeSessionTitlesByProfile.v1"
    let pinnedSessionIDsByProfileKey = "conduit.pinnedSessionIdsByProfile.v1"
    let pinnedRepliesByProfileKey = "conduit.pinnedRepliesByProfile.v1"
    let pinnedRepliesByDashboardKey = "conduit.pinnedRepliesByDashboard.v2"
    let hostPinsAdoptedKey = "conduit.hostPinsAdopted.v1"
    let phoneOnlyPinsKey = "conduit.phoneOnlyPins.v1"
    /// The phone-only marks whose value on the phone is pinned (issue 4192).
    let phoneOnlyPinnedKey = "conduit.phoneOnlyPinned.v1"
    let hostPinWriteLedgerKey = "conduit.hostPinWriteLedger.v1"
    let voiceJobSessionIDsByProfileKey = "conduit.voiceJobSessionIdsByProfile.v1"
    let activeProfileKey = "conduit.activeProfile"
    private let themePreferenceKey = "conduit.themePreference"
    let dashboardURLKey = "conduit.dashboardURL"
    let modelVisibilityKey = "conduit.modelVisibility.v1"
    let profileOrderKey = "conduit.profileOrder.v1"
    let sessionFilterOrderKey = "conduit.sessionFilterOrder.v1"
    let reviewSummaryCacheKey = "conduit.reviewSummaryCache.v1"
    /// The chats' own notes, which Hermes never stores (issue 3394).
    let localChatNoteCacheKey = "conduit.localChatNotes.v1"
    /// The runtime sessions a /btw or /background ran on from here, with
    /// their profile: an answer that comes after its chat left the screen
    /// is saved for that chat (issue 3394).
    var sideAgentProfilesBySession: [String: String] = [:]
    let knownProfilesKey = "conduit.knownProfiles.v1"
    /// Each known profile's name, for Siri and Shortcuts.
    let knownProfileNamesKey = "conduit.knownProfileNames.v1"
    /// Per-dashboard copies of profile-level presentation choices (#148).
    /// Profile names repeat across Hermes servers ("default" everywhere), so
    /// these are keyed by dashboard UUID. The pre-scoping global values were
    /// adopted by the registry's first dashboard.
    let activeProfileByDashboardKey = "conduit.activeProfileByDashboard.v1"
    let profileOrderByDashboardKey = "conduit.profileOrderByDashboard.v1"
    let modelVisibilityByDashboardKey = "conduit.modelVisibilityByDashboard.v1"
    let modelQuickPicksByDashboardKey = "conduit.modelQuickPicksByDashboard.v1"
    let profileAppearanceStore: ProfileAppearanceStore
    var activeSessionTitlesByProfile: [String: String] = [:]
    var pinnedSessionIDsByProfile: [String: [String]] = [:]
    /// Pins shared with Hermes' own flag where the host has it (#555).
    var sessionPinSync = SessionPinSync()
    var hostPinWriteChain: Task<Void, Never>?
    /// Session ids of chats started as Voice background jobs, per profile,
    /// newest last. Presentation only (the session-list badge).
    @Published var voiceJobSessionIDsByProfile: [String: [String]] = [:]
    let chatResumeCoordinator: ChatResumeCoordinator
    let recoverySequence: ChatResumeRecoverySequence
    let clearSessionPresentationCache: () -> Void
    let initialChatResumeServerIdentity: String?

    var chatOwnSessionIDsCache: [ChatOwnSessionIDsKey: Set<String>] = [:]

    var activeChatSessionSummaryCache: (key: ActiveChatSessionSummaryKey, row: SessionSummary?)?

    init(
        defaults: UserDefaults = .standard,
        chatResumeCoordinator: ChatResumeCoordinator? = nil,
        recoverySequence: ChatResumeRecoverySequence = ChatResumeRecoverySequence(),
        loadSavedConnection shouldLoadSavedConnection: Bool = true,
        dashboardRegistry preloadedRegistry: SavedDashboardRegistry? = nil,
        clearSessionPresentationCache: @escaping () -> Void = {
            SessionPresentationCache.shared.clear()
        },
        sessionRenameOperations: SessionRenameOperation.Operations? = nil,
        sessionCatalogLoader: ((Bool) async throws -> [SessionSummary])? = nil,
        profileDiscoveryLoader: (@MainActor () async throws -> [String: Any])? = nil,
        reconnectScheduler: ChatResumeReconnectScheduler? = nil,
        reconnectExecutor: ChatResumeReconnectExecutor? = nil,
        chatResumeLifecycleOperations: ChatResumeLifecycleOperations = .live,
        groupChatOperations: GroupChatLifecycleOperations = .live,
        sessionPresentationCache: SessionPresentationCache = .shared,
        offlineChatCache: OfflineChatCacheStore? = nil,
        sessionYoloStore: SessionYoloStore? = nil,
        conversationIdentityIndex: ConversationIdentityIndex? = nil,
        profileAppearanceStore: ProfileAppearanceStore? = nil,
        presentationCacheDebounceSuspension: (@Sendable (Duration) async throws -> Void)? = nil,
        deviceConditionsUpdates: AnyPublisher<DeviceConditions, Never>? = nil
    ) {
        self.presentationCacheDebounceSuspension =
            presentationCacheDebounceSuspension
            ?? { duration in try await Task.sleep(for: duration) }
        self.defaults = defaults
        self._combinedBotsHomeOrder = Published(wrappedValue: CombinedBotsHomeOrder.load(defaults))
        self._combinedPinnedChatOrder = Published(wrappedValue: PinnedChatOrder.loadCombined(from: defaults))
        // The picture you show in rooms over Links (RoomLooks.swift).
        self._roomPersonPicture = Published(wrappedValue: RoomLooksUpload.storedPersonPicture(defaults))
        let noticeChannel = NotifierPluginNoticeChannel.load(from: defaults)
        self.notifierPluginNoticeChannel = noticeChannel
        // The saved Update notices choice holds from the first status read.
        let initialRuntime = DashboardRuntime(
            notifierPlugin: NotifierPluginStatus(
                followsMain: noticeChannel.followsMain,
                asksToUpdate: noticeChannel.asksToUpdate
            ),
            conversationIdentityIndex: conversationIdentityIndex
        )
        self._runtimeOnScreen = Published(wrappedValue: initialRuntime)
        // The registry (and its legacy migration) loads before any connection
        // hydration: scoped auth records are meaningless without it.
        let initialRegistry = preloadedRegistry
            ?? SavedDashboardMigrator.loadRegistry(defaults: defaults)
        self.savedDashboardRegistry = initialRegistry
        // Screens that ask for a plugin update word it for a host that
        // manages the plugin from launch, before its status is read.
        PluginUpdateAsk.setActive(managedBy: NotifierPluginStatus.Remembered.managedBy(for: initialRegistry.activeDashboardID, in: defaults))
        // #1317 kept Off for older installs; Recent holds for every install
        // that hasn't picked one now (issue 1583).
        defaults.removeObject(forKey: ProjectChatsInChats.retiredDeviceDefaultKey)
        self.profileAppearanceStore = profileAppearanceStore ?? ProfileAppearanceStore(defaults: defaults)
        self.sessionPresentationCache = sessionPresentationCache
        self.offlineChatCache = offlineChatCache ?? Self.makeDefaultOfflineChatCache()
        self.sessionYoloStore = sessionYoloStore ?? SessionYoloStore(defaults: defaults)
        self.chatResumeCoordinator = chatResumeCoordinator
            ?? ChatResumeCoordinator(store: ChatResumeStore(defaults: defaults))
        self.recoverySequence = recoverySequence
        self.clearSessionPresentationCache = clearSessionPresentationCache
        sessionRenameOperationsOverride = sessionRenameOperations
        sessionCatalogLoaderOverride = sessionCatalogLoader
        profileDiscoveryLoaderOverride = profileDiscoveryLoader
        self.reconnectScheduler = reconnectScheduler ?? scheduleChatResumeReconnectTask
        self.reconnectExecutor = reconnectExecutor
        if reconnectExecutor == nil {
            let probe: @MainActor (String) async -> Bool = { baseURL in
                await GatewayReadinessProbe.answers(baseURL)
            }
            gatewayReadinessProbe = probe
        }
        self.chatResumeLifecycleOperations = chatResumeLifecycleOperations
        self.groupChatOperations = groupChatOperations
        self.initialChatResumeServerIdentity = defaults
            .string(forKey: Self.chatResumeServerIdentityKey)
            .flatMap(Self.normalizedStoredChatResumeIdentity)
            ?? defaults.string(forKey: "conduit.dashboardURL")
                .flatMap(Self.normalizedChatResumeServerIdentity)
        chatResumeBehavior = self.chatResumeCoordinator.behavior
        chatReturnSurface = defaults.string(forKey: Self.chatReturnSurfaceKey)
            .flatMap(ChatReturnSurface.init(rawValue:)) ?? .conversation
        let initialDashboardID = initialRegistry.activeDashboardID
        if let primaryDashboardID = initialRegistry.dashboards.first?.id {
            self.profileAppearanceStore.adoptLegacyAppearance(into: primaryDashboardID)
        }
        defaultProfileName = self.profileAppearanceStore.loadDefaultName(dashboardID: initialDashboardID)
        profileAvatarURLs = self.profileAppearanceStore.loadAvatarURLs(dashboardID: initialDashboardID)
        // Straight into the runtime: AppState isn't initialized yet.
        initialRuntime.profileGlowPicks = self.profileAppearanceStore.loadGlowColors(dashboardID: initialDashboardID)
        initialRuntime.profileDeviceNames = self.profileAppearanceStore.loadDeviceNames(dashboardID: initialDashboardID)
        initialRuntime.profileBotTitles = self.profileAppearanceStore.loadBotTitles(dashboardID: initialDashboardID)
        initialRuntime.profileHermesNames = self.profileAppearanceStore.loadHermesNames(dashboardID: initialDashboardID)
        appIconChoice = AppIconChoice(alternateIconName: UIApplication.shared.alternateIconName)
        themePreference = ThemePreference(
            rawValue: defaults.string(forKey: themePreferenceKey) ?? ""
        ) ?? .dark
        adoptLegacyProfilePreferences(into: initialRegistry.dashboards.first?.id)
        modelVisibility = scopedModelVisibility(dashboardID: initialDashboardID)
        modelQuickPicks = storedModelQuickPicks()[Self.dashboardPreferenceBucket(initialDashboardID)] ?? ModelQuickPicks()
        if let savedFilterOrder = defaults.stringArray(forKey: sessionFilterOrderKey) {
            sessionFilterOrder = Self.normalizedSessionFilterOrder(savedFilterOrder)
        }
        // Straight into the runtime: at launch nothing on screen reacts yet.
        let launchProfile = defaults.string(forKey: activeProfileKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "default"
        runtimeOnScreen.activeProfile = launchProfile.isEmpty ? "default" : launchProfile
        displayPreferences = storedDisplayPreferences(dashboardID: initialDashboardID, profile: activeProfile)
            ?? ProfileDisplayPreferences()
        // The global key is what cold launch opens (the resume state and
        // tests key off it). Mirror it into the active dashboard's entry so
        // the two can never disagree after launch; this also seeds the entry
        // on upgrade from pre-scoping builds.
        if let initialDashboardID {
            rememberActiveProfile(activeProfile, for: initialDashboardID)
        }
        activeSessionTitlesByProfile = defaults.dictionary(forKey: activeSessionTitlesByProfileKey) as? [String: String] ?? [:]
        if let data = defaults.data(forKey: pinnedSessionIDsByProfileKey),
           let stored = try? JSONDecoder().decode([String: [String]].self, from: data) {
            pinnedSessionIDsByProfile = stored
        }
        adoptLegacyDashboardLists(into: initialDashboardID)
        loadDashboardLists(dashboardID: initialDashboardID)
        allProfilesChatsSettings = AllProfilesChatsSettings(defaults: defaults)
        loadPinnedReplies(adoptingLegacyInto: initialDashboardID)
        let phoneOnly = Set(defaults.stringArray(forKey: phoneOnlyPinsKey) ?? [])
        sessionPinSync = SessionPinSync(
            adopted: Set(defaults.stringArray(forKey: hostPinsAdoptedKey) ?? []),
            phoneOnly: phoneOnly,
            phoneOnlyPinned: defaults.stringArray(forKey: phoneOnlyPinnedKey).map { Set($0) }
                ?? Self.legacyPhoneOnlyPinned(phoneOnly, pins: pinnedSessionIDsByProfile),
            writeLedger: Set(defaults.stringArray(forKey: hostPinWriteLedgerKey) ?? [])
        )
        // Marks saved before their values took them from the local pins just
        // now; save them, as a dashboard switch clears those pins.
        if !phoneOnly.isEmpty, defaults.stringArray(forKey: phoneOnlyPinnedKey) == nil {
            defaults.set(sessionPinSync.phoneOnlyPinned.sorted(), forKey: phoneOnlyPinnedKey)
        }
        // The read ledger is the selected dashboard's (`loadDashboardLists`).
        if let data = defaults.data(forKey: voiceJobSessionIDsByProfileKey),
           let stored = try? JSONDecoder().decode([String: [String]].self, from: data) {
            voiceJobSessionIDsByProfile = stored
        }
        // The chat on screen's turn edges publish as AppState's, so the
        // held screens that read them wait while covered
        // (`ChatState.edgeChanges`); the rest of the chat is observed on
        // its own (issue 828).
        shownChatEdges = chatOnScreen.edgeChanges.sink { [weak self] _ in
            self?.objectWillChange.send()
            // The open chat's turn ending lets its held dot count.
            self?.scheduleAppIconBadgeRefresh()
        }
        // The bot on screen's too: the held screens read its projects and
        // scheduled jobs, so they stay behind the hold until it's rebuilt
        // for observed reads.
        shownBotChanges = screenBot.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        // The runtime on screen's changes publish as AppState's, whichever
        // it is.
        runtimeOnScreenChanges = $runtimeOnScreen
            .map { $0.objectWillChange }
            .switchToLatest()
            .sink { [weak self] _ in self?.objectWillChange.send() }
        appIconBadgeUpdates = appIconBadgeChanges()
        // The profile pictures' starter faces (ProfileAvatarView).
        botFaceDirectoryUpdates = shownBotRosterChanged.sink { [weak self] _ in
            guard let self else { return }
            BotFaceDirectory.shared.update(self.shownBotRoster)
        }
        otherBotFaceDirectoryUpdates = $combinedDashboardBots
            .receive(on: DispatchQueue.main)
            .sink { read in
                BotFaceDirectory.shared.updateOthers(read.mapValues(\.bots))
            }
        // Hydrate the visible profile list from the persisted known-profile
        // cache before any discovery runs. A cold launch must not present an
        // effectively empty list — starting from `[]` is what let a single
        // failed /api/profiles refresh collapse the picker to one entry and
        // persist that degraded list over the complete cache. The union also
        // heals a cache a pre-fix build already degraded: `default` and the
        // remembered active profile are re-added on first launch.
        profiles = orderedProfiles(
            (defaults.stringArray(forKey: knownProfilesKey) ?? []) + [activeProfile, "default"]
        )
        restoreActiveSessionState(for: activeProfile)
        restorePinnedSessions(for: activeProfile)
        // The saved Chats list and the chat it opens on are read ahead off
        // the main thread now, while the sign-in reads the keychain, so the
        // saved copy launch shows comes from memory more often than from a
        // file decoded on the main thread (issue 1963).
        if shouldLoadSavedConnection, let initialDashboardID {
            self.offlineChatCache.prefetch(dashboardID: initialDashboardID, profile: activeProfile, transcripts: 1)
        }
        if shouldLoadSavedConnection {
            beginLaunchSignIn()
        }
        // The monitor publishes on the main actor (willSet: `current` still
        // holds the old value, so the handler uses the one it is given).
        let monitor = DeviceConditionsMonitor.shared
        lastPathGeneration = monitor.current.pathGeneration
        networkPathUsable = monitor.current.pathSatisfied
        deviceConditionsSubscription = (deviceConditionsUpdates ?? monitor.$current.eraseToAnyPublisher())
            .sink { [weak self] conditions in
                MainActor.assumeIsolated { self?.deviceConditionsChanged(conditions) }
            }
        // After init's own defaults reads, so they don't queue behind it.
        sessionPresentationCache.prewarm()
        installRichDiffReader()
        installRichReviewReader()
        // Draft edits/clears schedule the shared chat sync, debounced.
        composerDraftStore.onChange = { [weak self] in
            self?.scheduleSharedChatSync()
        }
    }

    /// A call that failed in the car for a reason the car couldn't name
    /// ("See your iPhone"), waiting for the phone's screen to come on.
    var carPlayFailureForPhone: String?

    // MARK: - Voice history (AppState+Voice.swift, AppState+AppLinks.swift, AppState+PinnedChatOrder.swift)
    //
    // Saved Gemini Live / GPT-Live calls and the Voice / Voice Jobs filters.
    // The conduit_push plugin writes a call's turns into the host's session
    // history (no agent turn) and keeps the voice tags; see VoiceHistory.swift.

    lazy var voiceHistoryClient = VoiceHistoryClient(request: { [weak self] path, method, body in
        guard let bridge = self?.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
        return try await bridge.requestJSON(path: path, method: method, body: body)
    })
    /// The same routes on the call's own dashboard (`callBridge`), for what
    /// a running call reads and keeps there: a chat's summary it reads.
    lazy var callVoiceHistoryClient = VoiceHistoryClient(request: { [weak self] path, method, body in
        guard let bridge = self?.callBridge else { throw DashboardTicketBridgeError.notReady }
        return try await bridge.requestJSON(path: path, method: method, body: body)
    })

    /// Voice tags from the Hermes host, keyed by `voiceHistoryKey`, then by
    /// session id.
    var voiceSessionTagsByKey: [String: [String: VoiceSessionTag]] {
        get { shownRuntime.voiceSessionTagsByKey }
        set { shownRuntime.voiceSessionTagsByKey = newValue }
    }
    /// Bumped whenever a call-chat link lands, so observers (the Sessions
    /// drawer's nests) can re-resolve parents the row list alone doesn't
    /// show changing.
    @Published var voiceCallChatLinksRevision = 0
    var voiceTagsFetchedAt: [String: Date] {
        get { shownRuntime.voiceTagsFetchedAt }
        set { shownRuntime.voiceTagsFetchedAt = newValue }
    }
    var voiceTagRefreshTask: Task<Void, Never>? {
        get { shownRuntime.voiceTagRefreshTask }
        set { shownRuntime.voiceTagRefreshTask = newValue }
    }

    /// The call being saved: set when a live call starts, cleared when it
    /// closes. Nothing reaches the host until the call ends: a save while
    /// the call runs stalled it, so the call is only checkpointed on the
    /// device meanwhile.
    var voiceCallRecorder: VoiceTranscriptRecorder?
    /// The dashboard the recorded call is on, and its bridge when it had
    /// one. Switching selects the next dashboard before it closes the call,
    /// so the call's saves never go by the selection. `client`: the client
    /// as the call began, which the hang-up asks for the chat's stored id
    /// after a switch away and back (issue 4475).
    var voiceCallDashboard: (id: String, owner: DashboardRuntimeOwner?, client: HermesClient?)?
    /// The chat the recorded call is attached to, linked to its row once saved.
    var voiceCallAttachment: VoiceCallAttachment?
    lazy var voiceCallChatLinks = VoiceCallChatLinks.load(from: defaults)
    /// Each compressed chat's ids, by any one of them, as the host last
    /// named them: a call is linked to its chat's newest id, and the open
    /// chat may be held by an earlier one (issue 4015). Read again with the
    /// voice tags, so not kept across launches.
    var voiceChatChains: [String: Set<String>] = [:]
    /// When each bot's kept calls were last read for its open Bot Chat, by
    /// dashboard and bot (`voiceHistoryKey`). Apart from the workspace's
    /// tags reads, which that read doesn't stand in for, and not a
    /// dashboard's own, so a read begun on one can be cleared from another.
    var botChatCallsFetchedAt: [String: Date] = [:]
    lazy var voiceSessionAliases = VoiceSessionAliases.load(from: defaults)
    var voiceCallCheckpointTask: Task<Void, Never>?
    var voiceCallTranscriptSubscription: AnyCancellable?
    var voiceCallCheckpointedTurns = 0
    var voiceCallCheckpointedAt = Date.distantPast
    /// What the last checkpoint stored, so one with nothing new (the
    /// 15-second timer in a quiet call) doesn't rewrite the outbox.
    var voiceCallCheckpointed: VoiceCallCheckpoint?
    /// The call whose closing save is still running: a job it started that
    /// reports in now is still tagged with its row.
    weak var closingVoiceCallRecorder: VoiceTranscriptRecorder?
    /// A closing save that runs longer than this no longer claims new jobs.
    var closingVoiceCallUntil: Date?
    /// A saved call the next live call continues (Resume Call).
    var pendingVoiceResume: (sessionID: String, context: VoiceResumeContext)?
    /// The home chat's latest turns, for a resumed call's new side chat
    /// (issue 3916): its first request carries them as a new call's does.
    var pendingResumeSideChatContext: String?
    /// The last call attached to a chat, which a reconnect in the same chat
    /// goes on as (#556) instead of starting a second call.
    var lastChatCall: (recorder: VoiceTranscriptRecorder, chatID: String, runtimeID: String?, dashboard: String, startedAt: Date, endedAt: Date)?
    /// Calls begun so far, so a hang-up's late lookup can tell a newer call
    /// has begun since.
    var voiceCallStarts = 0
    /// The call kept with its chat whose transcript is open (#556).
    @Published var chatCallTranscript: VoiceChatCall?
    /// Profile under which `chatCallTranscript` was fetched, so media in its
    /// cards resolves against the call's profile rather than `activeProfile`.
    var chatCallTranscriptProfile: String?
    /// The call card tap whose fetch may still set the transcript.
    var chatCallTranscriptRequest: UUID?
    /// A call Hermes made (#449) that the live call now connecting answers.
    var pendingHermesCall: HermesCallOpening?
    /// Opens the voice of a call answered in CallKit; the CallKit call's
    /// end cancels it.
    var hermesCallOpenTask: Task<Void, Never>?
    /// The answered call whose open may still end what it opened; cleared
    /// when voice starts any other way.
    var hermesCallOpenGeneration: UUID?
    /// What the live call now connecting was called about, read by its
    /// session builders (reconnects included) until the call closes.
    var liveHermesCall: HermesCallOpening?
    /// The question and approval cards the live call from Hermes has heard
    /// of, in its instructions or a note, by request id.
    var hermesCallToldCards: Set<String> = []
    /// The engine of the live call whose work Hermes may call about.
    var hermesCallbackEngine: VoiceCallEngine?
    /// Keeps the host's call presence while a live or Classic call runs
    /// (#449, issue 5271), and the profile and dashboard it was set for.
    var hermesCallPresenceTask: Task<Void, Never>?
    var hermesCallPresenceProfile: String?
    var hermesCallPresenceDashboardID: UUID?
    /// The last call's "away", which a new call's presence goes after.
    var hermesCallPresenceRelease: Task<Void, Never>?
    /// A call from Hermes rings or runs in CallKit (HermesNativeCalls): like
    /// a CarPlay or Watch call, it keeps transport recovery going with the
    /// phone locked.
    @Published var isNativeHermesCallActive = false
    /// That call was answered here (not only ringing): see
    /// `isNativeCallVoiceSurfaceActive`.
    @Published var isNativeHermesCallAnswered = false
    /// Whether Conduit's phone screen is up, for a classic call's restart
    /// after an interruption (#1145). Test seam.
    var hermesCallPhoneOnScreen: @MainActor () -> Bool = { PhoneScenePresence.isInForeground }
    /// Whether the answered call's own voice runs (HermesNativeCalls). Test seam.
    var hermesCallVoiceRunning: @MainActor () -> Bool = { HermesNativeCalls.shared.isCallVoiceRunning }
    /// The call's CallKit mute: a classic voice the call opens while muted
    /// doesn't start listening on its own.
    var isNativeHermesCallMuted = false
    /// A profile's call settings on the host (AppState+HermesCalls), for
    /// the dashboard and profile in `hermesCallsStatusKey`.
    @Published var hermesCallsStatus: HermesCallsStatus?
    var hermesCallsStatusKey: String?
    /// Every read and save of `hermesCallsStatus` takes the next number;
    /// the shown status is from the highest one accepted, so a read answering
    /// late can't replace what a newer read or a save set.
    var hermesCallsStatusGeneration: UInt64 = 0
    /// Numbers the checks of the Watch's voices: only the newest's answers count.
    var watchCallVoiceChecks: UInt64 = 0
    var hermesCallsStatusAcceptedGeneration: UInt64 = 0
    /// Per dashboard and profile, the number of its last save: a read of
    /// that profile asked before it is older than what was saved. Other
    /// profiles' reads still land.
    var hermesCallsStatusSavedGeneration: [String: UInt64] = [:]
    lazy var hermesCallsClient = HermesCallsClient(request: { [weak self] path, method, body in
        guard let bridge = self?.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
        return try await bridge.requestJSON(path: path, method: method, body: body)
    })
    /// The call watches of the running call ("call me when it's done"), on
    /// its own dashboard (`callBridge`), which may not be the one on screen.
    lazy var callHermesCallsClient = HermesCallsClient(request: { [weak self] path, method, body in
        guard let bridge = self?.callBridge else { throw DashboardTicketBridgeError.notReady }
        return try await bridge.requestJSON(path: path, method: method, body: body)
    })
    /// Calls whose closing save is still running, so the outbox doesn't
    /// save the same turns alongside it (possibly into a second new row).
    var voiceTranscriptsSaving: Set<String> = []
    /// What the live call now connecting continues, read by its session
    /// builders (reconnects included) until the call closes.
    var liveVoiceResumeContext: VoiceResumeContext?
    @Published var isPreparingVoiceResume = false
    /// Ended calls on the active dashboard and profile still waiting in the
    /// outbox, for Voice settings.
    @Published var pendingVoiceCallSaves = 0
    /// Set when the active host answered that it can't store voice calls
    /// (no plugin route, or no session store). Queued calls are kept.
    @Published var voiceCallSavesBlocked = false
    @Published var isSavingQueuedVoiceCalls = false
    /// What the last Save Now did, shown under the button until the next.
    @Published var voiceCallSaveNowResult: String?
    /// The key and waiting count the result was written for: it goes once
    /// either changes (another profile, or a later retry saved some).
    var voiceCallSaveNowResultState: (key: String, pending: Int)?

    /// Files sessions under Voice or Voice Jobs, here at once and on the
    /// host for every device.
    var voiceTagChain: Task<Void, Never>? {
        get { shownRuntime.voiceTagChain }
        set { shownRuntime.voiceTagChain = newValue }
    }
    var voiceTagGeneration: Int {
        get { shownRuntime.voiceTagGeneration }
        set { shownRuntime.voiceTagGeneration = newValue }
    }

    @Published var waitingCall: WaitingCall?

    // MARK: Minimised live voice

    /// The live call whose sheet was swiped away. The call keeps running
    /// while the conversation stays usable, and a bar above the composer
    /// brings the sheet back. Only End, a spoken goodbye, or a boundary
    /// teardown ends it.
    /// A call that fails while minimised keeps its bar on purpose: tapping
    /// it shows why and offers Try again or End. The bar clears on End (in
    /// the sheet or on the bar), a spoken goodbye, opening that mode again
    /// (from its sheet, the composer mic or Siri),
    /// another mode taking over, CarPlay releasing a stopped call, and
    /// boundary teardown (disconnect, sign-out, server or profile change).
    @Published var minimisedLiveVoice: VoiceCallEngine?

    /// The profile the live call runs on, read as it starts (all-live
    /// stage 2). It stays the call's when another profile on the same
    /// dashboard opens, so the call goes on there: see `voiceCallProfile`.
    var liveCallProfile: String?
    /// The bot a call started in its Bot Chat speaks as (issue 2768): its
    /// keys, voice, persona and memory, while the call's chat, jobs and
    /// settings stay on `liveCallProfile`. Nil for any other call, and once
    /// the bot couldn't start the call's mode (`availabilityAsCallSpeaker`).
    /// Set as the call starts, cleared as it ends.
    var liveCallSpeaker: String?
    /// The start that set `liveCallSpeaker`, so an availability check left
    /// over from an earlier call never clears a newer call's bot.
    var liveCallSpeakerStart = UUID()
    /// The bot the running call started with, so a start that fell back
    /// to the workspace asks the bot again on Try again.
    var liveCallBot: String?
    /// A call that ended off its profile hands its jobs back to the profile
    /// on screen once its hang-up has let go of what it asked to be called
    /// about (`callEndedOffItsProfile`); set while that waits.
    var callEndedOffProfileHandBack: Task<Void, Never>?
    /// The ended call's profile while its hand-back waits.
    var callProfileHandingBack: String?
    /// The dashboard the live call runs on, read as it starts (no-switch
    /// stage 2). It stays the call's when another combined dashboard shows,
    /// so the call goes on through that dashboard's runtime: see
    /// `voiceCallDashboardID`.
    var liveCallDashboardID: UUID?
    /// Calls being started on another combined dashboard with no switch
    /// (`onFarCallDashboard`), by dashboard: from the start's first step to
    /// its last, the window in which the call has begun and no sheet, bar
    /// or engine says so yet (`isLiveCallUp`). That dashboard's connection
    /// is held as a running call's is (issue 3164).
    var farCallStartsInFlight: [UUID: Int] = [:]
    /// CarPlay's Chats reads holding another combined dashboard's quiet
    /// sign-in open (`readFarCallDashboardChats`): kept connected through
    /// the read, as a call's start keeps it, but its socket can still be
    /// handed to another profile, so a call or chat started meanwhile goes
    /// in place.
    var farChatReadsInFlight: [UUID: Int] = [:]
    /// The dashboard whose far chat's resume after a quiet sign-in waits
    /// for its socket to be free for the chat's profile: a call start
    /// there to end, or a frame to finish going out
    /// (`resumeFarChatAfterReconnect`, which records and clears it).
    var farChatResumeOwedAfterCallStart: UUID?
    /// The ended call's dashboard while its hand-back waits.
    var callDashboardHandingBack: UUID?

    // MARK: - Read state (#454) (AppState+Session.swift, AppState+ChatList.swift, AppState+PinSync.swift, AppState+Reconciliation.swift)

    /// Each dashboard's read ledger is saved under its own key, as its stars
    /// and orders are: another combined dashboard's chat opened in place
    /// reads and writes on that dashboard's runtime, and saves under that
    /// dashboard, not over the one on screen's (issue 3768).
    static func chatReadLedgerKey(scope: String) -> String { "conduit.chatReadLedger.v1.\(scope)" }
    /// The one ledger builds before issue 3768 kept for the whole app: the
    /// first dashboard to read one's (`storedChatReadLedger`).
    static let legacyChatReadLedgerKey = "conduit.chatReadLedger.v1"

    // MARK: - Quoting into the composer (#385) (AppState+Composer.swift, AppState+ChatResume.swift, AppState+BotMode.swift)

#if DEBUG
    /// Cancellations `noteComposerUserEdit()` has made (tests): the latch's
    /// own evidence, since a cancellation that finds nothing published to
    /// clear publishes nothing either. Test-only; compiled out of release
    /// builds.
    var composerEditCancellationCount = 0
#endif

    /// The failed send's error under the composer (`ChatState.sendFailureShown`).
    var sendFailureShown: String? {
        get { shownChat.sendFailureShown }
        set { shownChat.sendFailureShown = newValue }
    }

    // MARK: - Group Chats (hosted rooms) (AppState+GroupChats.swift, AppState+ProfileSettings.swift)

    var groupChatPhase: GroupChatPhase {
        get { shownRuntime.groupChatPhase }
        set { shownRuntime.groupChatPhase = newValue }
    }
    var groupCapabilities: GroupCapabilities? {
        get { shownRuntime.groupCapabilities }
        set { shownRuntime.groupCapabilities = newValue }
    }
    var groupRooms: [GroupRoom] {
        get { shownRuntime.groupRooms }
        set { shownRuntime.groupRooms = newValue }
    }
    /// The rooms this Hermes hosts with people you've linked that Group
    /// Chats lists until they start, and the people New Group Chat can
    /// invite (RoomDrafts.swift).
    var linkedRoomDrafts: LinkedRoomDrafts? {
        get { shownRuntime.linkedRoomDrafts }
        set { shownRuntime.linkedRoomDrafts = newValue }
    }
    /// The rooms people you've linked invited this Hermes to, which Group
    /// Chats lists with the drafts (RoomInvites.swift).
    var linkedRoomInvites: LinkedRoomInvites? {
        get { shownRuntime.linkedRoomInvites }
        set { shownRuntime.linkedRoomInvites = newValue }
    }
    /// Reads the invites again for a while after a Link is made
    /// (RoomInvites.swift followLinkedRoomInvites).
    var linkedRoomInviteFollow: Task<Void, Never>? {
        get { shownRuntime.linkedRoomInviteFollow }
        set { shownRuntime.linkedRoomInviteFollow = newValue }
    }
    /// One read of each Linked Rooms list at a time (issue 2359).
    let linkedRoomDraftsReader = LinkedRoomListRead()
    /// A drafts read asked for with the people that hasn't run yet.
    var linkedRoomDraftsPeopleAsked: Bool {
        get { shownRuntime.linkedRoomDraftsPeopleAsked }
        set { shownRuntime.linkedRoomDraftsPeopleAsked = newValue }
    }
    let linkedRoomInvitesReader = LinkedRoomListRead()
    let linkedRoomApprovalsReader = LinkedRoomListRead()
    /// What your agents' turns in rooms other people host wait for you to
    /// approve, which Group Chats lists first (RoomApprovals.swift).
    var linkedRoomApprovals: LinkedRoomApprovals? {
        get { shownRuntime.linkedRoomApprovals }
        set { shownRuntime.linkedRoomApprovals = newValue }
    }
    /// The approvals answered here, by id: a read already under way when
    /// one was answered can't bring its row or card back.
    var answeredLinkedRoomApprovalIDs: Set<String> {
        get { shownRuntime.answeredLinkedRoomApprovalIDs }
        set { shownRuntime.answeredLinkedRoomApprovalIDs = newValue }
    }
    /// The open copy's opening tail read failed: its next tick reads the
    /// tail again.
    var activeRoomCopyNeedsTail = false
    /// Whether the open copy's opening tail has been read: the messages
    /// after it are new (Read replies aloud reads them).
    var activeRoomCopyTailRead = false
    /// Bumped by a change made here to who and what Group Chats lists (a
    /// copy's delete, a Block, a leave or take out), so a copies,
    /// approvals, drafts or invites read it overtook is dropped: issued
    /// before the change, it could list what the change took away
    /// (issue 2347).
    var linkedRosterGeneration: Int {
        get { shownRuntime.linkedRosterGeneration }
        set { shownRuntime.linkedRosterGeneration = newValue }
    }
    /// Your Hermes' copies of the rooms other people host that your agents
    /// joined, which Group Chats lists after your own (RoomCopies.swift).
    var linkedRoomCopies: LinkedRoomCopies? {
        get { shownRuntime.linkedRoomCopies }
        set { shownRuntime.linkedRoomCopies = newValue }
    }
    /// The hosted rooms whose bots are talking now (each room's driver is
    /// working), read while Bots Home shows (`refreshTalkingRooms`), for
    /// its live-rooms row and the "In <room>" pills.
    var talkingRoomIDs: Set<String> {
        get { shownRuntime.talkingRoomIDs }
        set { shownRuntime.talkingRoomIDs = newValue }
    }
    /// `groups.list` has answered since the group state was last cleared:
    /// until then the Bots list shows the rooms kept from its last answer on
    /// this dashboard (`shownGroupRooms`, #1533). Published so a room a
    /// launch waits on opens as soon as Hermes lists it (#1597).
    var groupRoomsListed: Bool {
        get { shownRuntime.groupRoomsListed }
        set { shownRuntime.groupRoomsListed = newValue }
    }
    /// The last `groups.list` answer was its last page: only then does a
    /// room missing from `groupRooms` prove it's gone.
    var groupRoomsComplete: Bool {
        get { shownRuntime.groupRoomsComplete }
        set { shownRuntime.groupRoomsComplete = newValue }
    }
    var keptGroupRoomsMemo: (key: String, rooms: KeptGroupRooms?)? {
        get { shownRuntime.keptGroupRoomsMemo }
        set { shownRuntime.keptGroupRoomsMemo = newValue }
    }
    /// Hermes Desktop's group chats, read from its ui_meta projection on the
    /// `default` profile (refreshed with the bot roster). Read-only here:
    /// Desktop drives their rounds, and `groups.*` cannot address them.
    var desktopGroupChats: [DesktopGroupChat] {
        get { shownRuntime.desktopGroupChats }
        set { shownRuntime.desktopGroupChats = newValue }
    }
    /// Hosted rooms' custom pictures (JPEG/PNG bytes) and the plugin's
    /// revision of each, keyed by room id (`GroupRoomPictures`).
    var groupRoomPictureData: [String: Data] {
        get { shownRuntime.groupRoomPictureData }
        set { shownRuntime.groupRoomPictureData = newValue }
    }
    var groupRoomPictureRevisions: [String: String] {
        get { shownRuntime.groupRoomPictureRevisions }
        set { shownRuntime.groupRoomPictureRevisions = newValue }
    }
    /// Moves on each time a room's picture is set or removed here, so a
    /// slower refresh or an older change can't undo a newer one. Never
    /// reset: a reset could make a change look as if it never happened.
    var groupRoomPictureGenerations: [String: Int] {
        get { shownRuntime.groupRoomPictureGenerations }
        set { shownRuntime.groupRoomPictureGenerations = newValue }
    }
    /// How many set or remove requests are still on their way for each
    /// room; a room drops out once all of them have settled.
    var groupRoomPicturesChanging: [String: Int] {
        get { shownRuntime.groupRoomPicturesChanging }
        set { shownRuntime.groupRoomPicturesChanging = newValue }
    }
    /// Whether the open chat's own sheet or prompt (Artifacts, Rename,
    /// Delete), or the open room's (its settings, info, picture, disband;
    /// issue 2064), covers it, so reading it doesn't clear its notifications
    /// yet (#1579). Set by V2ConversationScreen, RootView and GroupChatView;
    /// nothing redraws on it.
    var chatCoveredBySheet = false
    /// Bot Screen sheets open now, from any surface: one covers the open
    /// chat like `chatCoveredBySheet` (#1832). Nothing redraws on it.
    var botScreenSheetsOpen = 0
    /// Usage Details sheets open now, from any list (RootView, the drawer, a
    /// project sheet, the persistent sidebar column): one covers the open
    /// chat like a Bot Screen does (issue 2699). Nothing redraws on it.
    var sessionUsageSheetsOpen = 0

    @Published var activeRoomSurface: GroupRoomSurface? {
        // A room takes the chat's place without changing the open chat.
        didSet {
            // Another room (or none): no screen of it has left yet.
            if oldValue?.room.roomID != activeRoomSurface?.room.roomID { roomScreenLeft = false }
            // Another room straight from one: its notifications are read too (issue 2064).
            if (oldValue == nil) != (activeRoomSurface == nil) || oldValue?.room.roomID != activeRoomSurface?.room.roomID {
                updateChatOnScreen()
            }
            // A far room's screen draws its own dashboard's runtime.
            if oldValue?.dashboardID != activeRoomSurface?.dashboardID {
                republishRuntime(farRoomRuntime, for: "room")
                farRoomMediaResolvers = [:]
            }
        }
    }
    /// How many of Bots Home's sections show now (BotsTalkingRoomsReader):
    /// while any does, a change to the chats reads the roster again for its
    /// unread dots (issue 4349). Nothing redraws on it.
    var botsHomeShowings = 0
    var botsHomeShowing: Bool { botsHomeShowings > 0 }
    /// That read, a change's burst coalesced into one.
    var botsHomeRosterReread: Task<Void, Never>?
    /// When Bots Home last read what its unread dots need beyond the
    /// talking rooms' read (issue 4349).
    var botsHomeUnreadReadAt: Date?
    /// The dashboard that read was for.
    var botsHomeUnreadReadFor: UUID?
    /// The open hosted room once Hermes has given its messages since it
    /// opened: until then it shows a kept or empty transcript, so its
    /// notifications haven't been read (issue 2064). Nothing redraws on it.
    var activeRoomLogRead: String? {
        didSet { if activeRoomLogRead != oldValue { updateChatOnScreen() } }
    }
    @Published var activeRoomReplay = GroupRoomReplay(roomID: "") {
        // An agent's new message may have a board kept for it (RoomBoards).
        didSet {
            roomReplayRevision &+= 1
            roomReplayChanged(from: oldValue)
            // New messages in the room on screen are read (issue 4349).
            noteShownRoomSeen()
        }
    }
    /// Counts every change to `activeRoomReplay`, so the header's kept
    /// statuses are read again after any replacement, even one that keeps
    /// the same range and newest event (issue 1968).
    var roomReplayRevision = 0
    /// The open room's boards on the host, oldest first (AppState+RoomBoards).
    @Published var activeRoomBoards: [RoomBoard] = []
    /// Boards replies name by line, by id, once read (LineBoards).
    var lineBoards: [String: RichBoard] {
        get { shownRuntime.lineBoards }
        set { shownRuntime.lineBoards = newValue }
    }
    /// Boards replies name that the plugin no longer has (pruned: the
    /// newest 500, a month), or answered in a shape Conduit can't draw:
    /// not asked for again, and the reply says one was there.
    var lineBoardsGone: Set<String> {
        get { shownRuntime.lineBoardsGone }
        set { shownRuntime.lineBoardsGone = newValue }
    }
    var lineBoardsAsked: Set<String> {
        get { shownRuntime.lineBoardsAsked }
        set { shownRuntime.lineBoardsAsked = newValue }
    }
    /// The dashboard and profile `lineBoards` were read from.
    var lineBoardsScope: String {
        get { shownRuntime.lineBoardsScope }
        set { shownRuntime.lineBoardsScope = newValue }
    }
    /// Bumped whenever `lineBoards` is forgotten, so a read from before
    /// stores nothing (issue 2083).
    var lineBoardsGeneration: Int {
        get { shownRuntime.lineBoardsGeneration }
        set { shownRuntime.lineBoardsGeneration = newValue }
    }
    var lineBoardsReadOverride: ((String) async throws -> [String: Any])?
    var roomBoardsTask: Task<Void, Never>?
    /// Tests read a room's boards here in place of the dashboard.
    var roomBoardsReadOverride: ((String) async throws -> [String: Any])?
    /// Tests take the room messages Read replies aloud would queue here
    /// (message id, text) in place of the reader.
    var roomReadAloudQueueOverride: ((String, String) -> Void)?
    @Published var activeRoomDriverStatus: GroupDriverStatus?
    /// In a room over Links, each member by id (`GET /rooms/people`): its
    /// owner and whether it's out. Read when the room opens, when Group
    /// Info does, and after taking one out.
    @Published var activeRoomPeople: [String: RoomPerson] = [:]
    /// How the open room's other people and their agents look, as their
    /// own Conduits gave it (RoomLooks.swift).
    @Published var activeRoomLooks = RoomLooks.empty
    /// How each room over Links on Bots Home looks, by dashboard and room
    /// (RoomLooks.swift), for its tile's faces.
    var homeRoomLooksByKey: [String: RoomLooks] {
        get { shownRuntime.homeRoomLooksByKey }
        set { shownRuntime.homeRoomLooksByKey = newValue }
    }
    var homeRoomLooksReadAt: [String: Date] {
        get { shownRuntime.homeRoomLooksReadAt }
        set { shownRuntime.homeRoomLooksReadAt = newValue }
    }
    /// The open room's host, as your Link names them, in a room someone
    /// else hosts (`GET /rooms/people`'s `home`).
    @Published var activeRoomHomeName: String?
    /// On the home: who's in the open room with none of their agents.
    @Published var activeRoomJustMe: [String] = []
    /// Whether every Hermes in the open room is the user's own, over Links
    /// both sides marked (`GET /rooms/people`'s `own_hermes`, plugin 0.169):
    /// its bots work as at home, so Group Info offers no room choices. Nil
    /// until the room's first people read lands (or fails, which reads as
    /// false: the rules hold), so such a room never shows them first.
    @Published var activeRoomOwnHermes: Bool?
    var activeRoomLooksReadAt: Date?
    /// When the open copy's room screen last read your agents' approvals:
    /// a quiet room's ticks read them only every
    /// `roomCopyQuietApprovalsInterval` (issue 2151).
    var activeRoomCopyApprovalsReadAt: Date?
    /// The room (epoch and id) whose looks are being read now.
    var activeRoomLooksReading: String?
    /// What was last given each dashboard's Hermes (`PUT /rooms/looks`).
    var sharedRoomLooks: [UUID: String] {
        get { shownRuntime.sharedRoomLooks }
        set { shownRuntime.sharedRoomLooks = newValue }
    }
    /// A looks share is on its way, and another change waits for it.
    var roomLooksSharing: Bool {
        get { shownRuntime.roomLooksSharing }
        set { shownRuntime.roomLooksSharing = newValue }
    }
    var roomLooksShareAgain: Bool {
        get { shownRuntime.roomLooksShareAgain }
        set { shownRuntime.roomLooksShareAgain = newValue }
    }
    /// Your room picture's changes so far: a read of the one Hermes keeps
    /// that started before the latest is dropped.
    var roomPersonPictureChanges = 0
    /// A change of your room picture on its way to Hermes: one at a time,
    /// so an older one can't land last (Settings waits on it).
    @Published var roomPersonPictureSaving = false
    /// Each bot's picture as sent, by the image it was made from.
    var roomLookPictures: [String: (image: UIImage, data: Data?)] = [:]
    /// The picture you show in rooms over Links, kept on this phone.
    @Published var roomPersonPicture: Data? = nil
    /// The latest people read started: an older one that answers later is
    /// dropped.
    var activeRoomPeopleRead = 0
    /// A poll's people read for posts it brought is under way.
    var activeRoomPeopleRereading = false
    /// A poll asked for another while one was under way: it runs next, so
    /// a post that came in meanwhile is named too.
    var activeRoomPeopleRereadWanted = false
    /// People reads this visit after one failed (in a copy, for your name),
    /// up to `roomCopyNameReadLimit`.
    var activeRoomPeopleRetries = 0
    /// Poll retries left for a roster read, even without an unnamed post.
    var roomRosterRetriesLeft = 0
    /// The missing range already covered by a people read on a failed tail,
    /// and the newest roster change seen there.
    var roomFailedGap: (cursor: Int, roster: Int)?
    /// The open room's last people read failed.
    var activeRoomPeopleReadFailed = false
    /// Whose the open room's people's posted messages are (RoomPosts.swift).
    @Published var activeRoomPostAttribution = RoomPostAttribution.none
    /// In a room someone else hosts, how your pending post stands as your
    /// Hermes last said; nil before it answers.
    @Published var activeRoomCopyPost: RoomPost? {
        didSet {
            // Another post, or none: what was asked about the last is moot.
            // The first answer about the same pending post isn't another.
            if activeRoomCopyPost == nil || (oldValue != nil && activeRoomCopyPost?.eventID != oldValue?.eventID) {
                activeRoomCopyPostAbsent = false
                activeRoomCopyPostWaits = 0
            }
        }
    }
    /// Your Hermes was asked about the pending post and doesn't have it.
    /// Published, as the waits are: either can change the pending row on a
    /// tick that changes nothing else.
    @Published var activeRoomCopyPostAbsent = false
    /// Ticks the pending post has been asked about since its copy took no
    /// more posts, or while your Hermes last said it's sending or posted,
    /// up to `roomCopyPostWaitLimit`.
    @Published var activeRoomCopyPostWaits = 0
    /// A refused post's text, for the room composer to take back.
    @Published var roomDraftHandBack: RoomDraftHandBack?
    @Published var roomApprovalAnswers: [String: RoomApprovalAnswer] = [:]
    /// Discussions whose Continue is on its way, so a second tap waits.
    @Published var continuingRoomDiscussions: Set<String> = []

    /// The last `activeRoomResponder` answer, keyed on what it reads, so a
    /// render that asks several times replays the log once.
    var roomResponderCache: (key: String, context: GroupRoomContext?, member: GroupMember?)?

    var roomMemberStatusCache: (inputs: RoomMemberStatusInputs, statuses: [String: GroupMemberStatus])?
    var roomSettledCache: (key: String, settled: Bool)?
    @Published var activeRoomSendInFlight = false
    /// A send whose outcome is unknown keeps its retry key (via the outbox):
    /// the retry reuses the SAME client event id, and the gateway's
    /// idempotent send turns the repeat into a no-op instead of a twin.
    @Published var pendingRoomMessage: GroupRoomOutbox.Pending?
    var groupRoomOutbox = GroupRoomOutbox()
    /// Pending sends of rooms that are not open, keyed by dashboard + room.
    /// Leaving a room mid-send (or with an ambiguous send) parks its retry
    /// key here; reopening restores it, so the text is never lost and a
    /// retry never mints a second id the gateway could not deduplicate.
    var parkedRoomOutboxes: [String: GroupRoomOutbox] = [:]
    /// Unsent room composer text, keyed like `parkedRoomOutboxes`. Kept
    /// between runs with the chat drafts.
    var groupRoomDrafts: [String: String] {
        get { composerDraftStore.roomTexts }
        set { composerDraftStore.roomTexts = newValue }
    }
    /// The events of rooms left this run, keyed like `parkedRoomOutboxes`:
    /// a room opened again shows them at once while its tail loads, and the
    /// tail replaces them (#1352).
    var keptRoomReplays: [String: GroupRoomReplay] = [:]
    /// The open room shows the events kept on the phone, opened while
    /// Hermes couldn't be reached, and when they were kept. Nil once Hermes
    /// has given the room's own.
    @Published var activeRoomSavedAt: Date?
    /// What the open room said when its log didn't come, so the poll that
    /// brings it takes it off the screen.
    var roomLoadFailureMessage: String?
    /// The saved chats' wipes when Hermes was asked for the events the open
    /// room is drawn from: a sign-out or Delete Saved Chats since keeps the
    /// room off the phone (`keepOpenRoomOnPhone`) until they're all read
    /// anew. A read of only what's new since doesn't count.
    var activeRoomReadWipes: Int?
    /// How many times every dashboard's saved chats were wiped this run, and
    /// each one's alone (the open room's removal counts as one); not a
    /// single deleted chat.
    var savedChatWipes = 0
    var savedChatWipesByDashboard: [UUID: Int] = [:]
    /// The files staged in a room's composer, kept with its text (between
    /// runs too). Their local copies are deleted when the draft is dropped.
    var groupRoomAttachments: [String: [Attachment]] {
        get { composerDraftStore.roomFiles }
        set { composerDraftStore.roomFiles = newValue }
    }
    /// The send-failure text currently shown in `errorMessage`, if any, so
    /// a settled send retires its own banner and nothing else.
    var roomSendErrorMessage: String?
    /// Rooms (keyed like `parkedRoomOutboxes`) with a `groups.send` still
    /// awaiting its answer. A room left and reopened mid-send shows its row
    /// as "Sending…", not "Not delivered", until that attempt resolves.
    /// Each send owns its entry by token, so a late send that outlived an
    /// identity teardown never retires a newer send's entry for the room.
    var inFlightRoomSendTokens: [String: UUID] = [:]

    /// Fences every in-flight room response and stops the poller. Runs at
    /// the server-identity boundary (with the rest of Bot Mode teardown), on
    /// a dashboard switch, and when a session open takes the viewport back.
    var groupRoomEpoch = 0
    /// The room the last open found gone (disbanded, or not found) as it
    /// read it, which closes back to the roster with nothing said: a
    /// notification's open says why (issue 2064). With the room epoch its
    /// close left, so a room, chat or dashboard opened since owns the screen.
    var roomFoundGoneOnOpen: (roomID: String, epoch: Int)?
    var groupRoomPollTask: Task<Void, Never>?
    /// The Group Chats probe asked again after a transient failure, so its
    /// notice clears on its own once Hermes answers (Eric 2026-11-04: it
    /// stayed after a reconnect the app never saw as a disconnect).
    var groupChatProbeRetry: TransientReadRetry {
        get { shownRuntime.groupChatProbeRetry }
        set { shownRuntime.groupChatProbeRetry = newValue }
    }
    /// The same for the bot roster's "Could not refresh bots".
    var botRosterRetry: TransientReadRetry {
        get { shownRuntime.botRosterRetry }
        set { shownRuntime.botRosterRetry = newValue }
    }

    /// The rooms in `keptRoomReplays`, the one left last at the end.
    var keptRoomReplayOrder: [String] = []
    /// Each room's reads in a row that failed.
    var talkingRoomMisses: [String: Int] {
        get { shownRuntime.talkingRoomMisses }
        set { shownRuntime.talkingRoomMisses = newValue }
    }
    /// A talking-rooms read is running.
    var talkingRoomsReading: Bool {
        get { shownRuntime.talkingRoomsReading }
        set { shownRuntime.talkingRoomsReading = newValue }
    }
    /// When the last talking-rooms read began.
    var talkingRoomsReadAt: Date? {
        get { shownRuntime.talkingRoomsReadAt }
        set { shownRuntime.talkingRoomsReadAt = newValue }
    }

    /// The room screens mounted, and whether each shows: the V2 shell
    /// keeps a hidden tab's screens mounted (#1827). Set by GroupChatView.
    var roomViewsShowing: [UUID: Bool] = [:]
    /// The open room's last screen went away while the room stayed open
    /// (a page pushed over it on one column).
    var roomScreenLeft = false

    // MARK: - Connection Repair (Round 6)

    /// Dashboards a repair registered for a new address, by sign-in or
    /// password reconnect (`registerRepairDashboard`); cleared when a
    /// repair begins (either entry) and once one connects, so a later
    /// repair never inherits them.
    var repairRegisteredDashboardIDs: Set<UUID> = []

    // MARK: - Saved dashboards (#148) (AppState+Dashboards.swift, AppState+SignIn.swift)

    /// Bumped on every dashboard switch; a restore that started under an
    /// older generation must not install its connection underneath a newer
    /// switch.
    /// Published so a screen holding the old dashboard's reads (Studio's cover) can close when it moves.
    @Published var dashboardSwitchGeneration: UInt64 = 0 {
        didSet { recomputeSavedCredentialRestore() }
    }

    /// In-flight saved-password credential restores (cold launch or dashboard
    /// switch), tracked with their switch generation so surfaces like CarPlay
    /// don't treat an active password/biometric restore as signed out before
    /// `connect(with:)` sets `connection` and `isConnecting`.
    private var activeSavedCredentialRestores: [(id: UUID, switchGeneration: UInt64?)] = []
    @Published var isRestoringSavedCredentials = false

    func beginSavedCredentialRestore(switchGeneration: UInt64? = nil) -> UUID {
        let token = UUID()
        activeSavedCredentialRestores.append((id: token, switchGeneration: switchGeneration))
        recomputeSavedCredentialRestore()
        return token
    }

    func endSavedCredentialRestore(_ token: UUID) {
        activeSavedCredentialRestores.removeAll { $0.id == token }
        recomputeSavedCredentialRestore()
    }

    func recomputeSavedCredentialRestore() {
        let active = activeSavedCredentialRestores.contains { restoreOwnsFlow($0.switchGeneration) }
        if isRestoringSavedCredentials != active {
            isRestoringSavedCredentials = active
        }
    }

    /// Dashboards whose saved password Face ID or Touch ID unlocked since
    /// launch, with a fingerprint of the password it unlocked: a different
    /// password saved later for the same dashboard asks again. Clearing the
    /// saved password (sign-out, removal, a switch to browser sign-in) drops
    /// it. The unlock holds while Conduit runs, also after a long time away,
    /// as a connected Conduit never asks again on return; a cold launch
    /// asks.
    var faceIDUnlockedDashboards: [UUID: SHA256.Digest] = [:]

    /// One Face ID or Touch ID unlock opens every saved dashboard for the
    /// rest of the launch: a switch to another Face ID dashboard doesn't ask
    /// again. Set by the first successful unlock; a cold launch asks.
    var faceIDUnlockedThisLaunch = false

    /// Face ID or Touch ID just passed in Conduit's own prompt, and the
    /// scene hasn't come back to active yet: iOS keeps it inactive for about
    /// 2 s while its animation ends (Gridania, 2026-12-18), which isn't the
    /// app switcher, so the privacy shield stays down. Cleared once the scene
    /// is active or goes to the background, and past
    /// `biometricUnlockHoldLimit` in any case: an inactive stretch that long
    /// is the app switcher or another interruption, which is shielded.
    @Published var biometricUnlockAwaitsActive = false
    /// How long an unlock's hold may last: the prompt's own inactive
    /// stretch was 2.3 s on Gridania (2026-12-18).
    var biometricUnlockHoldLimit: TimeInterval = 4
    /// Counts each unlock's hold, so only the newest one's limit ends it.
    var biometricUnlockHolds = 0

    /// Dashboards that ask again despite the launch's unlock: their saved
    /// password was cleared (sign-out, removal, a switch to browser sign-in)
    /// since. Their next unlock takes them out.
    var faceIDRelockedDashboards: Set<UUID> = []

    /// Face ID or Touch ID for a saved password. Test seam.
    var unlockWithFaceID: @MainActor () async -> Bool = {
        guard BiometricAuth.isAvailable else { return false }
        return await BiometricAuth.authenticate(reason: AppLocalization.string("Unlock Conduit"))
    }

    // MARK: - Session management (AppState+Session.swift)

    var isReadingNewestCatalogPage: Bool {
        get { shownRuntime.isReadingNewestCatalogPage }
        set { shownRuntime.isReadingNewestCatalogPage = newValue }
    }

    // MARK: - Bot management (create / edit / delete / avatars) (AppState+BotMode.swift)

    var keptBotRosterMemo: (key: String, roster: KeptBotRoster?)? {
        get { shownRuntime.keptBotRosterMemo }
        set { shownRuntime.keptBotRosterMemo = newValue }
    }

    /// Whether Hermes can generate pictures, as last asked
    /// (`refreshPictureGeneration`).
    var canGeneratePictures: Bool {
        get { shownRuntime.canGeneratePictures }
        set { shownRuntime.canGeneratePictures = newValue }
    }

    // MARK: - New Chat (AppState+Session.swift)

    /// A New Chat on its way: the app's own, tapped while Conduit connects or
    /// synchronizes, or a widget's. Its chat shows at once as the new, empty
    /// one it will be, and Hermes creates it once it can.
    @Published var pendingNewChat: WidgetWorkspaceID? {
        didSet {
            guard oldValue != pendingNewChat else { return }
            // A chat an earlier New Chat created isn't this one: the New
            // Chat draft is this chat's from here.
            if pendingNewChat != nil { shownChat.newChatOpenedSessionID = nil }
            schedulePendingComposerSendCheck()
            updateChatOnScreen()
        }
    }
    /// The app's own New Chat is creating its chat right now.
    @Published var isStartingNewChat = false

    // MARK: - Reactions (AppState+Reactions.swift)

    /// Test seam for the `message.react` transport; production leaves it
    /// nil and uses the live client.
    var messageReactionSender: (@MainActor (_ sessionId: String, _ target: MessageReactionTarget, _ emoji: String?) async throws -> MessageReactionResult)?

    // MARK: - Chat takeover (AppState+NotifierPlugin.swift, AppState+ChatTakeover.swift, AppState+SendMessage.swift, AppState+YoloAndReasoning.swift)
    //
    // A send refused because Hermes Desktop or a terminal owns the chat
    // (SESSION_NOT_OWNED) offers "Take over"; see ChatTakeover.swift.

    /// Each bot's work, for the Bot Chat's Work strip and panel
    /// (AppState+BotWorkstreams.swift).
    /// Which bots' hosts can have a Bot Screen, as read (BotScreen.swift).
    let botScreens = BotScreenSupport()
    /// The same, read for other combined dashboards' bots through their
    /// kept connections (a far chat's menu), by dashboard.
    var farBotScreens: [UUID: BotScreenSupport] = [:]

    lazy var screenBotWork: BotWorkStore = {
        let store = BotWorkStore()
        store.onWorkstreamsChanged = { [weak self] in self?.workstreamsChanged() }
        store.onWorkChanged = { [weak self] in self?.searchedWorkChanged() }
        store.onRefusalGone = { [weak self] in self?.forgetSaidError($0) }
        return store
    }()
    /// An empty inert store used when a far chat's kept connection dropped,
    /// so its Work surfaces never fall back to the screen dashboard's work.
    let emptyBotWork = BotWorkStore()

    /// Each bot's work on the dashboard in scope: the one on screen's, or,
    /// with another dashboard's runtime in scope (a far Bot Chat's Work
    /// panel), that runtime's own.
    var botWork: BotWorkStore {
        let runtime = shownRuntime
        return runtime === runtimeOnScreen ? screenBotWork : runtime.botWork
    }

    /// What the host's notifier plugin serves; Settings nudges an update.
    var notifierPlugin: NotifierPluginStatus {
        get { shownRuntime.notifierPlugin }
        // A plugin that just said it takes on-screen reports gets the turn
        // already running; one that answered without Pulse ends the Pulse
        // this dashboard remembered.
        set {
            let oldValue = shownRuntime.notifierPlugin
            shownRuntime.notifierPlugin = newValue
            guard actingOnRuntimeOnScreen else { return }
            // Before the host has answered, the manager it last reported.
            let askedBefore = PluginUpdateAsk.managedAsk
            PluginUpdateAsk.setActive(managedBy: notifierPlugin.managedBy ?? (notifierPlugin.state == .unknown
                ? NotifierPluginStatus.Remembered.managedBy(for: activeDashboardID, in: defaults) : nil))
            // The Watch words its plugin failures from the phone's shared context.
            if PluginUpdateAsk.managedAsk != askedBefore { shareWatchCallVoices() }
            if oldValue.state != notifierPlugin.state {
                updateChatOnScreen()
                forgetPulseHomeIfGone()
                readPulseHomeIfUnknown()
                sharePulseQuiet()
            }
            // An open room's boards, once the plugin says it keeps them.
            if oldValue.reports(RoomBoard.capability) != notifierPlugin.reports(RoomBoard.capability) {
                refreshActiveRoomBoards()
            }
            // Each bot's workstreams, once the plugin says it keeps them, so
            // a resolved one leaves the Chats list.
            if !oldValue.reports(BotWorkstreamsClient.capability), servesBotWorkstreams {
                readUnreadBotsWork()
            }
        }
    }
    /// The plugin on its repository's main branch, once read. A reset for
    /// another host keeps it (`freshNotifierPluginStatus`).
    var latestNotifierPluginVersion: String?
    /// The stable plugin version, once read; kept like the latest.
    var stableNotifierPluginVersion: String?
    /// What each plugin version brings, once read (NotifierPluginChangelog).
    @Published var notifierPluginChangelog: NotifierPluginChangelog?
    /// Which plugin versions the update notice asks for (Settings >
    /// Conduit plugin > Update notices).
    @Published var notifierPluginNoticeChannel: NotifierPluginNoticeChannel
    /// Apple Health sharing with one Hermes profile.
    /// Off until the user turns it on in Settings > Health.
    @Published var healthSyncPreferences = HealthSyncPreferences.load()
    lazy var healthSync = HealthSyncEngine(source: HealthKitDataSource(), deviceName: { UIDevice.current.name })
    /// Calendar, Reminders, Focus and phone status shared with one Hermes
    /// profile, and the calendar changes Hermes asks for (AppState+PhoneSync).
    lazy var phoneSync: PhoneSyncEngine = {
        let engine = PhoneSyncEngine(calendarSource: EventKitPhoneSource(), statusSource: DevicePhoneStatusSource(),
                                     defaults: defaults, deviceName: { UIDevice.current.name },
                                     focusReader: { await HermesFocusFilter.currentReading() })
        engine.onRanWithoutAsking = { [weak self] in _ = await self?.runPhoneSync(reason: .answered) }
        return engine
    }()
    /// Pending debounced calendar-change sync task; cancelled when a newer
    /// EventKit burst notification arrives.
    var phoneCalendarDebounceTask: Task<Void, Never>?

    /// The settings Hermes may change, and the changes it asked for
    /// (AgentSettings.swift).
    lazy var agentSettings = AgentSettingsSync(defaults: defaults)
    /// Preferences shared with this profile's other devices through the
    /// plugin (SyncedPreferences.swift, #1089).
    lazy var syncedPreferences = SyncedPreferencesController(defaults: defaults)
    /// Confirmations Hermes asks this iPhone to present (PresentedScreens.swift),
    /// and the cards it shows on a voice conversation's screen.
    lazy var presentedScreens: PresentedScreensSync = {
        let sync = PresentedScreensSync(defaults: defaults)
        sync.onCards = { [weak self] cards in self?.showPresentedCards(cards) }
        sync.onWaiting = { dashboard, profile, ids, askedAt in
            Task { await Self.clearAnsweredConfirms(dashboardID: dashboard, profile: profile, waiting: ids, askedAt: askedAt) }
        }
        return sync
    }()
    /// Lightweight mirror flags for the lazy `floatingLiveCard` controller so
    /// transport recovery, sign-out and privacy-shield checks never initialize
    /// `AVSampleBufferDisplayLayer` unless a card was actually floated.
    var isFloatingLiveCardActive = false
    var isFloatingLiveCardPiPActive = false
    var floatingLiveCardDashboardID: UUID?

    /// Floating live card popped out of a chat into an in-app overlay and
    /// system Picture in Picture (FloatingLiveCardController.swift, issue 4702).
    lazy var floatingLiveCard: FloatingLiveCardController = {
        let controller = FloatingLiveCardController()
        controller.onActiveChanged = { [weak self] state in
            self?.isFloatingLiveCardActive = state != nil
            self?.floatingLiveCardDashboardID = state?.dashboardID
        }
        controller.onPiPActiveChanged = { [weak self] active in
            guard let self else { return }
            let wasActive = self.isFloatingLiveCardPiPActive
            self.isFloatingLiveCardPiPActive = active
            if wasActive, !active, !self.isSceneActive, !self.keptDashboardRuntimes.isEmpty {
                self.dropKeptDashboardRuntimesAfterGrace()
            }
        }
        controller.onRestoreFromPiP = { [weak self] state in
            self?.openFloatingLiveCardChat(state)
        }
        controller.isBiometricLockRequired = { [weak self] in
            self?.floatingCardDashboardRequiresBiometricLock ?? false
        }
        controller.canonicalDurableID = { [weak self] sessionID, dashboardID, profile in
            guard let self else { return nil }
            if let dashboardID, dashboardID != self.dashboardIDOnScreen,
               let kept = self.keptDashboardRuntimes[dashboardID] {
                return kept.runtime.conversationIdentityIndex.durableID(forRuntime: sessionID, profile: profile)
            }
            return self.conversationIdentityIndex.durableID(forRuntime: sessionID, profile: profile)
        }
        controller.firstNamedDurableID = { [weak self] sessionID, dashboardID, profile in
            guard let self else { return nil }
            if let dashboardID, dashboardID != self.dashboardIDOnScreen,
               let kept = self.keptDashboardRuntimes[dashboardID] {
                return kept.runtime.conversationIdentityIndex.firstNamedDurableID(forRuntime: sessionID, profile: profile)
            }
            return self.conversationIdentityIndex.firstNamedDurableID(forRuntime: sessionID, profile: profile)
        }
        controller.catalogDurableOwner = { [weak self] sessionID, dashboardID, profile in
            guard let self else { return nil }
            let rows: [SessionSummary]
            if let dashboardID, dashboardID != self.dashboardIDOnScreen,
               let kept = self.keptDashboardRuntimes[dashboardID] {
                rows = kept.runtime.sessions
            } else {
                rows = self.sessions
            }
            if let row = rows.first(where: {
                ($0.profile.map { Self.profilesMatch($0, profile) } ?? true) &&
                ($0.id == sessionID || $0.storedSessionId == sessionID || $0.alternateIds.contains(sessionID))
            }) {
                return row.storedSessionId ?? row.id
            }
            return nil
        }
        return controller
    }()
    /// A card Hermes showed during a Classic voice conversation, open over it.
    @Published var classicVoiceCard: PresentedCard?
    /// The cards `classicVoiceCard` holds, so ones arriving while it's open
    /// join it instead of replacing it.
    var classicVoiceCardParts: [PresentedCard] = []
    /// The Go confirmation for Apple Maps that opens without a tap, and
    /// until when: Hermes was just seen asking for it in the chat on screen,
    /// on that chat's profile.
    var mapsNavigateExpected: (promptID: String, profile: String, until: Date)?

    lazy var chatTakeoverClient = ChatTakeoverClient(request: { [weak self] path, method, body in
        guard let bridge = self?.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
        return try await bridge.requestJSON(path: path, method: method, body: body)
    }, profileParameter: { [weak self] in
        self?.notifierPlugin.dashboardProfileParameter ?? "profile"
    })

    /// The refused chat's takeover offer or progress. The composer shows it
    /// only while that chat is the active one.
    @Published var chatTakeover: ChatTakeoverState? {
        didSet { returnHeldTakeoverMessageIfEnded() }
    }
    var chatTakeoverTask: Task<Void, Never>?
    /// The refused typed message an automatic takeover keeps and sends
    /// itself once the chat is Conduit's (issue 2140).
    var chatTakeoverHeldMessage: ChatTakeoverHeldMessage?
    /// The automatic takeover a typed send's refusal just started: the
    /// words that come back from that send are kept for it rather than put
    /// back in the composer.
    var chatTakeoverKeepsRefusedWords: String?
    var chatTakeoverReadyCount = 0

    /// The chat Conduit last took over automatically. A send refused again
    /// right after that offers the button instead of looping; a successful
    /// send clears it.
    var chatTakeoverAutomaticSessionID: String?
    /// The call requests `submitComposerForCall` is sending, while it is:
    /// their takeover waits in the call, not in the composer. A list, so
    /// calls overlapping on another text keep their own marks.
    var callSubmissionTexts: [String] = []


    // MARK: - Slash Commands (AppState+SlashCommands.swift)

    var lastSlashCatalogPayload: AnyCodable? {
        get { shownRuntime.lastSlashCatalogPayload }
        set { shownRuntime.lastSlashCatalogPayload = newValue }
    }
    var slashCatalogOwner: String? {
        get { shownRuntime.slashCatalogOwner }
        set { shownRuntime.slashCatalogOwner = newValue }
    }
    var slashCatalogAskedOwner: String? {
        get { shownRuntime.slashCatalogAskedOwner }
        set { shownRuntime.slashCatalogAskedOwner = newValue }
    }
    var slashCatalogPayloads: [String: AnyCodable] {
        get { shownRuntime.slashCatalogPayloads }
        set { shownRuntime.slashCatalogPayloads = newValue }
    }
    var slashCommandsByOwner: [String: [SlashCommand]] {
        get { shownRuntime.slashCommandsByOwner }
        set { shownRuntime.slashCommandsByOwner = newValue }
    }

    // MARK: - Profiles and preferences (AppState+SessionCatalog.swift, AppState+TranscriptHistory.swift, AppState+Profiles.swift, AppState+Clarify.swift, AppState+Projects.swift)

    /// Dashboard and profile scopes whose plugin refused the history page
    /// route this run (`HistoryPage.isRefusedForScope`).
    var historyPageRefusedScopes: Set<String> {
        get { shownRuntime.historyPageRefusedScopes }
        set { shownRuntime.historyPageRefusedScopes = newValue }
    }

    /// Scopes whose plugin couldn't run the route or never answered, and when
    /// it's asked again (`HistoryPage.pausesScope`).
    var historyPagePausedScopes: [String: Date] {
        get { shownRuntime.historyPagePausedScopes }
        set { shownRuntime.historyPagePausedScopes = newValue }
    }

    /// Profile list reads sent, and the newest of them whose list (with
    /// names) was taken, so an older answer landing after it doesn't commit.
    var profileListReadsSent: UInt64 {
        get { shownRuntime.profileListReadsSent }
        set { shownRuntime.profileListReadsSent = newValue }
    }
    var profileListReadCommitted: UInt64 {
        get { shownRuntime.profileListReadCommitted }
        set { shownRuntime.profileListReadCommitted = newValue }
    }

    /// The project a rename or delete is running for; a second one waits.
    @Published var projectMutationID: String?

    // MARK: - Scheduled jobs (AppState+ScheduledJobs.swift, AppState+ProfileConfig.swift, AppState+KeptAnswers.swift)

    /// Counts display saves that landed, so a config read sent before one
    /// doesn't put the older choice back.
    var displayPreferencesWriteRevision = 0
    /// The same for time-zone saves, which come back in that config read
    /// too but are counted apart, so a display save doesn't cost the zone.
    var timeZoneWriteRevision = 0
    /// Display settings reads sent, and the newest whose answer was taken,
    /// so an older read landing after it (or failing after it) doesn't put
    /// its settings back.
    var displayPreferencesReadsSent: UInt64 = 0
    var displayPreferencesReadCommitted: UInt64 = 0

    /// The reads every connection makes, sent with its ticket rather than
    /// each after the step before it: the profile list, the chat list's
    /// newest page and the display settings. Each step takes its answer
    /// through `startupReads.read`, or reads again when something changed
    /// since. Only through a saved dashboard's bridge, whose own stores hold
    /// its session; never through the page.
    let startupReads = StartupReads()

    /// Numbers the reads whose answers are kept as they're asked, and the
    /// writes as they land: an answer is kept only over an older one, so a
    /// read asked before a save, a forget or another read never puts its
    /// answer back over theirs (#1533).
    var keptAnswerTurns = 0
    /// The number of the answer kept, per dashboard, profile and route.
    var keptAnswerTurnsKept: [String: Int] = [:]
    /// What changed the kept answers since a read still out was asked.
    var keptAnswerChanges = KeptAnswerChanges()
    /// The screens' reads on their way, by where their answers will be kept.
    var screenReadsOut: [ScreenReadOut] = []

    /// Bumped by each busy mode picked, so a read that was already out
    /// doesn't put the old one back.
    var busyInputModeWriteRevision = 0

    // MARK: - Clarify lifecycle (AppState+Clarify.swift, AppState+StreamingText.swift, AppState+ChatSupport.swift)

    /// Injectable relay transport for per-question batch answers. Production
    /// resolves through the shared PushNotificationService; tests inject
    /// canned outcomes to pin the released-vs-qid-locked handling.
    var relayQuestionResponder: (_ requestId: String, _ questionId: String, _ answer: String) async throws -> PushNotificationService.RelayQuestionOutcome =
        { requestId, questionId, answer in
            try await PushNotificationService.shared.respondToRelayDecisionQuestion(
                requestId: requestId,
                questionId: questionId,
                answer: answer
            )
        }

    /// In-memory tokens for approvals currently submitting an RPC on this device.
    /// This state is ephemeral and never persisted. Restored approval cards
    /// from disk without an active RPC in flight yield to authoritative replays.
    var liveApprovalSubmissions = Set<ApprovalSubmissionIdentity>()
    /// Input prompts withdrawn (`request.cancel`) while this device's answer
    /// was in flight, with the cancel reason. The gateway drops an answer for
    /// a closed request, so the send's completion must not claim "Sent".
    var withdrawnInFlightInputPrompts = [String: String]()
    /// Request ids of input prompts whose answer this device is sending right
    /// now. Like `liveApprovalSubmissions`: a `.submitting` card without one
    /// lost its send to an ownership fence, and only an authoritative replay
    /// of the still-open request can make it answerable again.
    var liveInputPromptSubmissions = Set<String>()
    /// Clarify answers this device is sending right now, counted by card
    /// (its request id on its own dashboard and profile; a form sends its questions one after another; separate cards'
    /// questions can overlap). Like `liveApprovalSubmissions`: a reopened
    /// chat keeps a `.submitting` question whose answer is still on its way,
    /// relay answers included, instead of reading it as lost (issue 2571).
    var liveClarifySubmissions = [ClarifySendKey: Int]()
    /// Clarify requests Hermes reported `resolved` while this device was
    /// still sending an answer: the send owns the card, and if it then fails
    /// the card settles as answered elsewhere rather than offer the question
    /// again (issue 3131). Cleared when the request's last send settles.
    var resolvedInFlightClarifyRequests = Set<ClarifySendKey>()
    /// Requests whose card settles as answered elsewhere when their last
    /// send ends, with the dashboard and profile whose card it is: a send
    /// refused after `resolved` (3131).
    var clarifySettlesOnLastSend = [ClarifySendKey: ClarifySendOwner]()
    /// Questions a fenced-off send left marked sending while another send of
    /// their request was still on its way, by card: they go back to
    /// answerable once the request's last send settles (#2636's review).
    var staleClarifyQuestionIds = [ClarifySendKey: Set<String>]()
    /// Connect-card answers on their way, by operation: which submission
    /// and the seq it went out at. A resume that rebuilds the card keeps
    /// its buttons waiting, and only that submission's failure reopens them.
    var liveConnectionSubmissions: [String: (token: UUID, seq: Int)] = [:]

    // MARK: - Chat support surfaces (AppState+StreamingText.swift, AppState+ChatSupport.swift, AppState+ResponseHaptics.swift, AppState+VoiceConversation.swift, AppState+WatchCalls.swift)


    /// A mode switch from a call screen is under way.
    var isSwitchingVoiceMode = false

    /// The live call screen a mode switch is waiting on to slide away. Its
    /// dismissal is the switch's own: it must neither close nor minimise
    /// the call that replaces it, which can be on the same engine (a
    /// hands-free Local Live call moving to Local).
    var voiceModeSwitchDismissing: VoiceCallEngine?

    /// The call mode a mode switch left behind when moving to a third-party
    /// live provider that may stop on consent (#5185). Tapping "Not Now" on
    /// that consent panel returns to this mode instead of ending the call;
    /// allowing consent or closing the call clears it.
    var voiceModeConsentFallback: VoiceModeConsentFallback?

    /// One-shot microphone mute carried onto the live engine reopened after
    /// declining consent, so a muted call stays muted when it returns (#5185).
    var consentFallbackStartsMutedEngine: VoiceCallEngine?

    /// How long a call's request to Hermes waits for a dropped chat
    /// connection before it is reported as not sent (#1060). A seam for tests.
    var voiceRequestConnectionWait: Duration = .seconds(20)

    /// The quick check of a quiet connection, or nil when there is nothing
    /// to check (no open socket, or one that spoke recently). A test seam.
    var quietTransportLiveness: @MainActor (HermesClient) async -> Bool? = { client in
        guard client.isConnected, client.quietInterval >= AppState.quietTransportCheckAfter else { return nil }
        return await client.checkLiveness()
    }

    var quietTransportCheckTask: Task<Void, Never>?

    // MARK: Apple Watch voice

    /// A call the Apple Watch started is being set up or served here
    /// (designs/apple-watch-voice-direct.md). Like CarPlay, it keeps
    /// transport recovery going with the phone locked, so its tokens, tools
    /// and job news reach Hermes.
    @Published var isWatchVoiceCallActive = false

    /// What the user last said in a Watch call, sent with the tool call
    /// it led to: the iPhone doesn't hear the call, and a change to the
    /// user's calendar, reminders or alarms takes their own yes.
    var watchCallUserTurn: (id: UUID, text: String)?

    /// The chat a Classic voice call started fresh, archived on the host
    /// when that call ends (#1124): Hermes Desktop's list leaves it out,
    /// Conduit keeps listing it with its calls, and the next turn anyone
    /// runs in it brings it back. Calls in an existing chat stay with it.
    var classicVoiceChatToArchive: (chatID: String, profile: String, dashboardID: UUID?)?
}

// MARK: - Live Turn Projection

/// What a running turn shows while it streams: the reply text so far and the
/// open thinking card. Both change at display cadence (about 20 to 30 times a
/// second for as long as a turn streams), so they publish here and never on
/// AppState. Every view that observes AppState, including the root view of
/// each sheet, re-renders on any AppState publish; a publish here re-renders
/// only the chat's live rows (`ChatLiveThinkingRow`, `ChatLiveStreamingRow`).
///
/// Only AppState's own coalescing, drawer pause and segment settling write
/// it, through AppState's `streamingText` and `liveReasoningSegment` (tests
/// use `setStreamingTextForTesting`, in debug builds only). Its setters are
/// internal since those moved to AppState+Session.swift (issue 828).
@MainActor
final class LiveTurnProjection: ObservableObject {
    @Published var streamingText = "" {
        didSet { reshape() }
    }
    @Published var reasoningSegment: AppState.LiveReasoningSegment? {
        didSet { reshape() }
    }
    /// Which live rows the turn shows, published only when one comes or
    /// goes: the chat's transcript draws them (TranscriptModel), and their
    /// text comes from the values above.
    @Published private(set) var shape = LiveTurnShape()

    private func reshape() {
        let next = LiveTurnShape(thinkingID: reasoningSegment?.id, streams: !streamingText.isEmpty)
        if next != shape { shape = next }
    }
}

/// The live rows a running turn shows, apart from their text.
struct LiveTurnShape: Equatable {
    /// The open thinking card's id.
    var thinkingID: String?
    /// The reply has text streaming in.
    var streams = false
}
