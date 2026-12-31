//
//  RootView.swift
//  Conduit
//
//  Root container — handles auth state and scene phase changes.
//

import SwiftUI
import UIKit

/// Whether the app switcher must not see the scene's content. A sheet is above
/// RootView's shield, so a sheet that can show a dashboard's content asks this
/// itself; ScenePrivacyShieldWindow covers whatever is presented over it.
enum ScenePrivacyShield {
    static func isRequired(
        scenePhase: ScenePhase,
        showLogin: Bool,
        showingContent: Bool,
        requiresBiometricLock: Bool,
        unlockAwaitsActive: Bool
    ) -> Bool {
        // The stretch iOS keeps the scene inactive after Conduit's own Face
        // ID prompt passed isn't the app switcher: the unlocked app shows,
        // for that stretch at most (`biometricUnlockHoldLimit`).
        if scenePhase == .inactive, unlockAwaitsActive { return false }
        return scenePhase != .active && !showLogin && showingContent && requiresBiometricLock
    }
}

/// RootView's shield is under every sheet, and a page or slide deck opened
/// over a sheet is under that sheet's own cover too. One window above every
/// presentation covers them all for the app switcher, by RootView's ruling
/// (issue 4964).
@MainActor
final class ScenePrivacyShieldWindow {
    weak var scene: UIWindowScene?
    private var window: UIWindow?

    /// The scene RootView is drawn in, read from its own window.
    struct SceneReader: UIViewRepresentable {
        let shield: ScenePrivacyShieldWindow

        func makeUIView(context: Context) -> Reader {
            let view = Reader()
            view.shield = shield
            return view
        }

        func updateUIView(_ uiView: Reader, context: Context) {
            uiView.shield = shield
        }

        final class Reader: UIView {
            weak var shield: ScenePrivacyShieldWindow?

            override func didMoveToWindow() {
                super.didMoveToWindow()
                if let scene = window?.windowScene { shield?.scene = scene }
            }
        }
    }

    var isCovering: Bool { window?.isHidden == false }

    func cover(_ shielded: Bool, colorScheme: ColorScheme?) {
        guard shielded, let scene else {
            window?.isHidden = true
            return
        }
        let window: UIWindow
        if let kept = self.window, kept.windowScene === scene {
            window = kept
        } else {
            self.window?.isHidden = true
            window = UIWindow(windowScene: scene)
            // Above the sheets, alerts and menus; never made key, so focus and
            // the keyboard stay where they were.
            window.windowLevel = .alert + 1
            window.backgroundColor = .clear
            let host = UIHostingController(rootView: ScenePrivacyShieldCover())
            host.view.backgroundColor = .clear
            window.rootViewController = host
            window.accessibilityElementsHidden = true
            self.window = window
        }
        let style: UIUserInterfaceStyle = switch colorScheme {
        case .dark: .dark
        case .light: .light
        default: .unspecified
        }
        window.overrideUserInterfaceStyle = style
        window.isHidden = false
    }
}

/// What the app switcher sees in place of a dashboard's content.
struct ScenePrivacyShieldCover: View {
    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color(.systemBackground).opacity(0.85))
            Image(systemName: "lock.fill")
                .scaledFont(.largeTitle)
                .foregroundStyle(.secondary)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// A tapped guest invite (GuestApp.openLink): Join as guest on its card, over the guest app, sign-in or
/// the full app, and over a sheet that's already up (sheetAboveAll). Its own modifier keeps RootView's
/// chain small enough to type-check.
struct GuestInviteLinkHost: ViewModifier {
    @ObservedObject var appState: AppState
    @ObservedObject var guestApp: GuestApp
    let isPrimaryWindow: Bool

    func body(content: Content) -> some View {
        content.sheetAboveAll(item: Binding(get: { isPrimaryWindow ? guestApp.linkedInvite : nil },
                                            // The sheet it showed over coming back (the one over it
                                            // closed) is written too, so a tap of the closed one shows it again.
                                            set: { if isPrimaryWindow { guestApp.linkedInvite = $0 } }),
                              preferredColorScheme: appState.themePreference.colorScheme) { linked in
            GuestJoinView(app: guestApp, invite: linked.text)
                .environmentObject(appState)
        }
    }
}

/// A sheet is above RootView's shield. Observe the phase inside the sheet:
/// sheetAboveAll can keep its original content in a separate hosting controller.
struct NeedsYouWidgetSheet: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var appState: AppState
    let requestID: UUID

    static func showsContent(
        requestID: UUID, presented: NeedsYouWidgetRequest?, scenePhase: ScenePhase,
        requiresBiometricLock: Bool, unlockAwaitsActive: Bool
    ) -> Bool {
        // The binding goes nil on sign-out, even before the sheet finishes dismissing.
        guard presented?.id == requestID else { return false }
        return !ScenePrivacyShield.isRequired(
            scenePhase: scenePhase, showLogin: false, showingContent: true,
            requiresBiometricLock: requiresBiometricLock, unlockAwaitsActive: unlockAwaitsActive
        )
    }

    var body: some View {
        let visible = Self.showsContent(
            requestID: requestID, presented: appState.presentedNeedsYouWidgetRequest, scenePhase: scenePhase,
            requiresBiometricLock: appState.activeDashboardRequiresBiometricLock
                || appState.floatingCardDashboardRequiresBiometricLock,
            unlockAwaitsActive: appState.biometricUnlockAwaitsActive
        )
        Group {
            if visible {
                NeedsYouSheet(store: appState.needsYou)
            } else {
                Color(.systemBackground)
                    .ignoresSafeArea()
                    .overlay(Image(systemName: "lock.fill").scaledFont(.largeTitle).foregroundStyle(.secondary))
                    .accessibilityHidden(true)
            }
        }
        .animation(nil, value: visible)
    }
}

struct RootView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @State private var isPrimaryWindow = false
    @State private var showPrivacyShield = false
    @State private var privacyShieldWindow = ScenePrivacyShieldWindow()
    @ObservedObject private var guestApp = GuestApp.shared

    /// The guest app shows when this device has guest access and no dashboard (GuestRootRoute).
    private var guestRoute: GuestRootRoute {
        GuestRootRoute.choose(hasDashboard: !appState.savedDashboardRegistry.dashboards.isEmpty,
                              hasGuestAccess: guestApp.hasAccess, wantsOwnLogin: guestApp.wantsOwnLogin)
    }

    static func shouldShowPrivacyShield(
        scenePhase: ScenePhase,
        showLogin: Bool,
        showingContent: Bool,
        requiresBiometricLock: Bool,
        unlockAwaitsActive: Bool = false
    ) -> Bool {
        ScenePrivacyShield.isRequired(
            scenePhase: scenePhase, showLogin: showLogin, showingContent: showingContent,
            requiresBiometricLock: requiresBiometricLock, unlockAwaitsActive: unlockAwaitsActive
        )
    }

    static func deferredUntilUnlocked<Value>(_ value: Value?, showLogin: Bool) -> Value? {
        showLogin ? nil : value
    }

    private func updatePrivacyShield(for phase: ScenePhase) {
        let showingContent = appState.connection != nil || appState.offlineChatPresentation != nil
        let shouldShield = Self.shouldShowPrivacyShield(
            scenePhase: phase,
            showLogin: appState.showLogin,
            showingContent: showingContent,
            requiresBiometricLock: appState.activeDashboardRequiresBiometricLock
                || appState.floatingCardDashboardRequiresBiometricLock,
            unlockAwaitsActive: appState.biometricUnlockAwaitsActive
        )
        if showPrivacyShield != shouldShield {
            showPrivacyShield = shouldShield
        }
        privacyShieldWindow.cover(shouldShield, colorScheme: appState.themePreference.colorScheme)
    }

    var body: some View {
        ZStack {
            // A cold launch that could not reach the server yet still shows
            // the app shell over the read-only saved copy (#99).
            if guestRoute == .guestApp {
                GuestRootView(app: guestApp)
                    .transition(.opacity)
            } else if appState.showLogin
                || (appState.connection == nil && appState.offlineChatPresentation == nil) {
                LoginView()
                    .transition(.opacity)
                    .overlay(alignment: .topLeading) {
                        // Guest settings' "Have your own Hermes?": the way back to the shared bots.
                        if guestApp.hasAccess, guestApp.wantsOwnLogin {
                            Button(AppLocalization.string("Shared bots", table: .rooms)) { guestApp.wantsOwnLogin = false }
                                .padding(16)
                                .accessibilityIdentifier("guest.back-to-shared")
                        }
                    }
            } else {
                MainView()
                    .transition(.opacity)
            }

            if let bridge = appState.dashboardTicketBridge {
                DashboardTicketBridgeView(bridge: bridge)
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            if !appState.showLogin && (appState.connection != nil || appState.offlineChatPresentation != nil) {
                FloatingLiveCardOverlay(controller: appState.floatingLiveCard) { state in
                    appState.openFloatingLiveCardChat(state)
                }
            }

            if showPrivacyShield {
                ScenePrivacyShieldCover()
            }
        }
        .background(ScenePrivacyShieldWindow.SceneReader(shield: privacyShieldWindow).allowsHitTesting(false))
        .animation(.easeInOut(duration: 0.2), value: appState.showLogin)
        // A sign-in code link asks here, above both the sign-in screen and
        // the app, so it survives the sign-in screen giving way to the app
        // while a saved dashboard connects at launch. These six show over a
        // sheet that's already up (sheetAboveAll), rather than waiting
        // unseen until it closes.
        .sheetAboveAll(item: $appState.pendingConnectLink, preferredColorScheme: appState.themePreference.colorScheme) { link in
            ConnectLinkSheet(link: link)
                .environmentObject(appState)
        }
        // A widget tap opens the list, not an approval. Keep the intent
        // until the primary window is connected and past sign-in; a drop
        // that takes the sheet down brings it back on reconnect, and only
        // the user's own dismissal (or sign-out) ends it.
        .sheetAboveAll(item: Binding(
            get: { isPrimaryWindow ? appState.presentedNeedsYouWidgetRequest : nil },
            set: { if $0 == nil, appState.isConnected, !appState.showLogin { appState.needsYouWidgetRequest = nil } }
        ), preferredColorScheme: appState.themePreference.colorScheme) { request in
            NeedsYouWidgetSheet(requestID: request.id)
                .environmentObject(appState)
        }
        // A Link invite, deferred while the sign-in screen is up so saved
        // dashboard names stay hidden until Face ID / sign-in completes.
        .sheetAboveAll(item: Binding(
            get: { Self.deferredUntilUnlocked(appState.pendingRoomLink, showLogin: appState.showLogin) },
            set: { if $0 == nil, !appState.showLogin { appState.pendingRoomLink = nil } }
        ), preferredColorScheme: appState.themePreference.colorScheme) { invite in
            RoomLinkOpenedSheet(invite: invite)
                .environmentObject(appState)
        }
        // A computer's pairing code the Camera read: Pair a Computer, deferred
        // while LoginView is locked so saved dashboard names aren't revealed
        // before Face ID authentication.
        .sheetAboveAll(item: Binding(
            get: { Self.deferredUntilUnlocked(appState.pendingComputerPairing, showLogin: appState.showLogin) },
            set: { if $0 == nil, !appState.showLogin { appState.pendingComputerPairing = nil } }
        ), preferredColorScheme: appState.themePreference.colorScheme) { link in
            PairComputerSheet(link: link)
                .environmentObject(appState)
        }
        // Conduit for desktop's code to sign this phone in: it asks before
        // anything is sent, over the sign-in screen too.
        .sheetAboveAll(item: $appState.pendingComputerSignIn, preferredColorScheme: appState.themePreference.colorScheme) { link in
            ComputerSignInSheet(link: link)
                .environmentObject(appState)
        }
        // An invite to a room whose notification was tapped: its join card.
        .sheetAboveAll(item: $appState.presentedRoomInvite, preferredColorScheme: appState.themePreference.colorScheme) { invite in
            RoomInviteSheet(invite: invite)
                .environmentObject(appState)
        }
        .modifier(LivePagesWidgetHost(appState: appState))
        // A feed's report whose notification was tapped.
        .sheetAboveAll(item: $appState.presentedFeedReport, preferredColorScheme: appState.themePreference.colorScheme) { row in
            V2FeedReportSheet(appState: appState, row: row)
                .environmentObject(appState)
        }
        // An approval in a room hosted elsewhere whose notification was
        // tapped: its card.
        .sheetAboveAll(item: $appState.presentedRoomApproval, preferredColorScheme: appState.themePreference.colorScheme) { approval in
            RoomApprovalSheet(approval: approval)
                .environmentObject(appState)
        }
        // A draft shared from another app before Conduit listed any chats,
        // with more than one dashboard it could be for (#812). An alert, so
        // it shows the same on iPad, where a dialog would need an anchor.
        .alert(
            Text("Which dashboard is this draft for?"),
            isPresented: Binding(
                get: { appState.sharedDraftChoice != nil },
                set: { presented in
                    if !presented, let choice = appState.sharedDraftChoice { appState.postponeSharedDraftChoice(choice) }
                }
            ),
            presenting: appState.sharedDraftChoice
        ) { choice in
            ForEach(choice.dashboards) { dashboard in
                Button {
                    appState.chooseDashboardForSharedDraft(dashboard.id, for: choice)
                } label: {
                    Text(verbatim: dashboard.label)
                }
            }
            Button(role: .destructive) {
                appState.discardSharedDraft(choice)
            } label: {
                Text("Discard Draft")
            }
            Button(role: .cancel) {
                appState.postponeSharedDraftChoice(choice)
            } label: {
                Text("Not Now")
            }
        } message: { _ in
            Text("Conduit didn't have your chats yet when you shared this. It opens in a new chat, and nothing is sent until you send it.")
        }
        // A `conduit://new` link with send=1 (issue 3389): its text is
        // shown and sent only on Send, since any app or web page can open a
        // link (Eric 2026-11-27).
        .alert(
            Text("Send this to Hermes?"),
            isPresented: Binding(
                get: { appState.newChatLinkConfirmation != nil },
                set: { presented in
                    if !presented, let confirmation = appState.newChatLinkConfirmation {
                        appState.discardNewChatLinkText(confirmation)
                    }
                }
            ),
            presenting: appState.newChatLinkConfirmation
        ) { confirmation in
            Button {
                appState.sendNewChatLinkText(confirmation)
            } label: {
                Text("Send")
            }
            Button {
                appState.editNewChatLinkText(confirmation)
            } label: {
                Text("Edit")
            }
            Button(role: .cancel) {
                appState.discardNewChatLinkText(confirmation)
            } label: {
                Text("Cancel")
            }
        } message: { confirmation in
            Text(verbatim: NewChatLinkConfirmation.preview(of: confirmation.text))
        }
        // On a Mac the system may not bring chat windows back after a
        // quit: once connected, the main window opens the kept ones it
        // didn't, once a launch (issue 931). An iPad brings back the ones
        // the user kept, and a window swiped away stays away.
        .task(id: appState.isConnected) {
            guard isPrimaryWindow, appState.isConnected, supportsMultipleWindows,
                  ProcessInfo.processInfo.isiOSAppOnMac, !appState.reopenedKeptChatWindows else { return }
            // The system's own restore first, so a window isn't asked for twice.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, !appState.reopenedKeptChatWindows else { return }
            appState.reopenedKeptChatWindows = true
            for key in appState.chatWindowsToReopen() {
                openWindow(id: V2ChatWindow.sceneID, value: key)
            }
        }
        .modifier(GuestInviteLinkHost(appState: appState, guestApp: guestApp, isPrimaryWindow: isPrimaryWindow))
        .modifier(GuestShareHost(appState: appState, guestApp: guestApp, isPrimaryWindow: isPrimaryWindow))
        .modifier(GuestTapHost(appState: appState, guestApp: guestApp, isPrimaryWindow: isPrimaryWindow,
                               rootIsHome: guestRoute == .guestApp))
        .modifier(GuestPhoneAskHost(appState: appState, desk: guestApp.phone, isPrimaryWindow: isPrimaryWindow))
        .modifier(GuestRingHost(appState: appState, calls: guestApp.reminderCalls, isPrimaryWindow: isPrimaryWindow))
        // A dashboard of one's own signed in: a later removal returns to the shared bots, not sign-in.
        .onChange(of: appState.savedDashboardRegistry.dashboards.isEmpty, initial: true) { _, empty in
            if !empty { guestApp.wantsOwnLogin = false }
        }
        // "Eric stopped sharing Furina": shown here, so it outlives the guest app the revoke ends.
        .alert(item: Binding(get: { isPrimaryWindow ? guestApp.revokedNotice : nil },
                             set: { if $0 == nil { guestApp.revokedNotice = nil } })) { notice in
            Alert(title: Text(verbatim: notice.title), dismissButton: .default(Text(AppLocalization.string("OK"))))
        }
        .onChange(of: scenePhase) { _, newPhase in
            updatePrivacyShield(for: newPhase)
            // Only the primary window drives the process-wide lifecycle: a
            // transient duplicate window's .background must never suspend a
            // conversation the primary window still presents. A chat
            // window's phase counts too (AppState.noteScenePhase).
            if isPrimaryWindow {
                appState.floatingLiveCard.noteSceneActive(newPhase == .active)
                appState.noteScenePhase(newPhase, scene: AppState.mainWindowScene)
            }
        }
        .onChange(of: appState.showLogin) { _, _ in
            updatePrivacyShield(for: scenePhase)
        }
        .onChange(of: appState.activeDashboardID) { _, _ in
            updatePrivacyShield(for: scenePhase)
        }
        .onChange(of: appState.biometricUnlockAwaitsActive) { _, _ in
            updatePrivacyShield(for: scenePhase)
        }
        .onAppear {
            guard !isPrimaryWindow else { return }
            // Multi-scene support exists for the CarPlay scene; a SECOND
            // foreground Conduit window is not a supported surface and
            // closes itself (the primary window releases its claim on close).
            if ConduitWindowClaimKeeper.claimPrimaryWindow() {
                isPrimaryWindow = true
                appState.startWakeListeningLifecycle()
                // A main window reopened (beside a chat window, or after
                // every window closed) counts from its first frame, not from
                // its next phase change. At launch nothing has been heard
                // yet: its phase is counted without running a change's
                // steps, which its phase changes run as before, so a chat
                // window closing later never leaves the app's phase without it.
                if appState.mergedScenePhase != nil {
                    appState.noteScenePhase(scenePhase, scene: AppState.mainWindowScene)
                } else {
                    appState.countScenePhaseBeforeAnyHeard(scenePhase, scene: AppState.mainWindowScene)
                }
            } else {
                // Environment-scoped dismissal: close THIS duplicate window
                // only. ID-scoped dismissal targets the WindowGroup and
                // would take the primary window down with it.
                dismissWindow()
            }
        }
        .onDisappear {
            if isPrimaryWindow {
                // A chat window left open alone decides the app's phase. The
                // main window counts as gone to the background first, so the
                // last window closing still runs the background steps.
                appState.noteScenePhase(.background, scene: AppState.mainWindowScene)
                appState.noteScenePhase(nil, scene: AppState.mainWindowScene)
                ConduitWindowClaimKeeper.releaseClaim()
            }
        }
    }
}

struct MainView: View {
    @EnvironmentObject var appState: AppState
    @AppStorage("conduit.ipadPersistentSidebar") private var prefersPersistentSidebar = false
    @AppStorage(SidebarLayoutMetrics.persistentSidebarWidths.key) private var storedSidebarWidth = Double(SidebarLayoutMetrics.persistentSidebarWidth)
    /// The sidebar's width while its line is dragged (`ColumnDivider`).
    @State private var draggedSidebarWidth: CGFloat?
    /// Conduit V2's tab shell (V2Shell.swift). Off brings back the drawer
    /// shell, the fallback while V2 is on its branch.
    @AppStorage(V2ShellPreference.key) private var useV2Shell = V2ShellPreference.defaultValue
    /// The tab whose chat this window showed, which iOS keeps for a launch
    /// after it ended Conduit in the background (V2ReopenedConversation).
    @SceneStorage(V2ReopenedConversation.sceneStorageKey) private var conversationOnLeave = ""
    @AppStorage(VoiceScreenAwake.preferenceKey) private var keepScreenAwake = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var availableWindowWidth: CGFloat = 0
    /// A banner is over the main screen's top (TipQueue).
    @State private var bannerOverMainScreen = false
    /// The window's side safe area, read here outside every navigation
    /// stack: the drawer shell's screens take it in place of what UIKit
    /// hands their stack (`windowSideContent`, #1900). V2 reads its own.
    @State private var windowSideInsets: WindowSideInsets?
    @State private var settingsPresentation: SettingsSnapshot?
    @State private var shouldPresentSettingsAfterSidebarDismissal = false
    /// The page Settings opens at next, for an in-app settings link.
    @State private var settingsOpensAt: ConduitAppLink.SettingsLink?
    @State private var chatTitlePendingRename: SessionSummary?
    /// The Keyboard Shortcuts sheet, from ⌘/ (KeyboardShortcuts.swift).
    @State private var showsKeyboardShortcuts = false
    /// The command palette overlay, from the round button or ⌘K (CommandPaletteView).
    @State private var showsCommandPalette = false
    @State private var chatTitlePendingDeletion: SessionSummary?

    private var sidebarPresentation: SidebarPresentation {
        SidebarLayoutPolicy.resolvePresentation(
            idiom: UIDevice.current.userInterfaceIdiom,
            prefersPersistentSidebar: prefersPersistentSidebar,
            availableWidth: availableWindowWidth
        )
    }

    /// Where V2 opens: read once, when the shell is made.
    private var conversationToReopen: V2ReopenedConversation.Launch? {
        guard !conversationOnLeave.isEmpty else { return nil }
        return V2ReopenedConversation.launch(
            stored: conversationOnLeave,
            lastChat: appState.chatResumeLastSessionReference(for: appState.activeProfile)?.kind,
            hasSavedCopy: appState.offlineChatPresentation?.displayedTranscript != nil,
            projects: appState.projects,
            showsPulse: appState.showsPulseScreen,
            showsInbox: appState.inboxScreenAvailability != .unsupported,
            opensNewChat: appState.chatResumeCoordinator.opensNewChat
        )
    }

    private var isPersistentSidebarActive: Bool { !useV2Shell && sidebarPresentation == .persistent }

    private var persistentSidebarWidth: CGFloat {
        SidebarLayoutMetrics.persistentSidebarWidths.resolved(
            draggedSidebarWidth.map { Double($0) } ?? storedSidebarWidth,
            window: availableWindowWidth,
            keeping: SidebarLayoutMetrics.minimumChatWidth
        )
    }

    private var isVoiceConversationShown: Bool {
        appState.showVoiceSheet || appState.showQwenLiveSheet || appState.showGeminiLiveSheet || appState.showGPTLiveSheet
            || appState.showGrokLiveSheet || appState.showLocalLiveSheet
    }

    var body: some View {
        sidebarLayoutContent
            // Tips in this window wait under a banner or a call's screen
            // (TipQueue); another window's banner doesn't hold them.
            .environment(\.tipsCovered, bannerOverMainScreen || appState.isVoiceCallScreenPresented)
        // Changes Hermes asked for or just made (AgentSettings.swift).
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
                AgentSettingsBanner(sync: appState.agentSettings)
                // A newer Conduit plugin for this dashboard's host.
                NotifierPluginUpdateBanner()
                // Send the report of a crash or freeze? (CrashReportOffer.swift)
                CrashReportBanner()
                // Another chat started waiting on the user (NeedsYou.swift);
                // a call's screen shows it over the call.
                if !appState.isVoiceCallScreenPresented {
                    NeedsYouBanner(store: appState.needsYou)
                }
                // Calendar changes Hermes asked for (AppState+PhoneSync.swift);
                // a call's screen shows them over the call.
                if !appState.isVoiceCallScreenPresented {
                    PhoneChangeOverlay(engine: appState.phoneSync)
                }
            }
            // Each banner takes no room while it has nothing to say: any
            // height means one is over the main screen, and tips wait
            // (TipQueue).
            .onGeometryChange(for: Bool.self) { $0.size.height > 0.5 } action: { shown in
                bannerOverMainScreen = shown
            }
        }
        // Every profile's waiting chats, read while Conduit is on screen.
        .task { await appState.runNeedsYouPoll() }
        // Confirmations Hermes asks to present (PresentedScreens.swift); a
        // call's screen shows its own over the call.
        .overlay(alignment: .bottom) {
            if !appState.isVoiceCallScreenPresented {
                presentedConfirmOverlay(inCall: false)
            }
        }
        .sheet(isPresented: $appState.showModelPicker) {
            ModelPickerView()
                .environment(\.conduitBackgroundOwner, appState.conversationBackgroundOwner)
                .foldAwareDetents([.medium, .large])
                .presentationBackground(.clear)
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        .sheet(isPresented: $appState.showContextSheet) {
            ContextSheet()
                .environment(\.conduitBackgroundOwner, appState.conversationBackgroundOwner)
                .foldAwareDetents([.medium])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        // Chat categories' New Category…, Rename… and Delete (issue 3658).
        .modifier(ChatCategoryPrompts(appState: appState))
        .sheet(item: $appState.sessionUsageTarget) { session in
            SessionUsageSheet(session: session)
                .foldAwareDetents([.medium])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        .sheet(isPresented: $appState.showWorkspaceSheet) {
            WorkspaceSheet()
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        .sheet(isPresented: $appState.showGatewaySheet) {
            GatewayDiagnosticsSheet()
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        .sheet(isPresented: $appState.showAgentsSheet) {
            DelegateAgentsSheet()
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        .sheet(item: $appState.chatCallTranscript) { call in
            VoiceChatCallTranscriptSheet(call: call)
                // A saved call's cards were kept by its chat's dashboard.
                .environment(\.richCardHostDashboard, appState.richCardHostDashboard)
                .environment(\.gatewayMediaFiles, appState.gatewayMediaResolver(
                    forDashboard: appState.richCardHostDashboard,
                    profile: appState.chatCallTranscriptProfile
                ))
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        // "Keep phone awake during voice conversations": report the main
        // window's voice-sheet state to `ScreenAwakeCoordinator`, which also
        // owns composer-dictation holds across all windows (#3900).
        .onChange(
            of: [
                keepScreenAwake,
                appState.showVoiceSheet,
                appState.showQwenLiveSheet || appState.showGeminiLiveSheet || appState.showGPTLiveSheet || appState.showGrokLiveSheet
                    || appState.showLocalLiveSheet
            ],
            initial: true
        ) { _, state in
            ScreenAwakeCoordinator.shared.setVoiceConversation(
                enabled: state[0],
                voiceSheetShown: state[1],
                liveSheetShown: state[2]
            )
        }
        // A voice conversation on screen keeps the backdrop drifting, as a
        // running turn does (InteractionIdleState).
        .onChange(of: isVoiceConversationShown, initial: true) { _, shown in
            InteractionIdleState.shared.setVoiceConversationShown(shown)
        }
        // Sign-out swaps this view out with a sheet possibly still up;
        // release only the main window's voice-sheet hold so an active
        // dictation in another chat window stays awake (#3900).
        .onDisappear {
            ScreenAwakeCoordinator.shared.setVoiceConversation(
                enabled: false,
                voiceSheetShown: false,
                liveSheetShown: false
            )
            InteractionIdleState.shared.setVoiceConversationShown(false)
        }
        // Swiping a running call away minimises it; End hangs up.
        .sheet(isPresented: $appState.showGeminiLiveSheet, onDismiss: { appState.liveVoiceSheetDismissed(.geminiLive) }) {
            GeminiLiveVoiceSheet(
                controller: appState.geminiLiveController,
                jobs: appState.voiceBackgroundJobSupervisor,
                appState: appState,
                waitsToStart: appState.waitingCall?.engine == .geminiLive,
                onClose: appState.closeGeminiLiveConversation,
                onRetry: { Task { await appState.geminiLiveController.start() } }
            )
            .safeAreaInset(edge: .top, spacing: 0) { callTopBanners }
            .overlay(alignment: .bottom) { presentedConfirmOverlay(inCall: true) }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $appState.showQwenLiveSheet, onDismiss: { appState.liveVoiceSheetDismissed(.qwenLive) }) {
            GeminiLiveVoiceSheet(
                controller: appState.qwenLiveController,
                jobs: appState.voiceBackgroundJobSupervisor,
                appState: appState,
                engine: .qwen,
                waitsToStart: appState.waitingCall?.engine == .qwenLive,
                onClose: appState.closeQwenLiveConversation,
                onRetry: { Task { await appState.qwenLiveController.start() } }
            )
            .safeAreaInset(edge: .top, spacing: 0) { callTopBanners }
            .overlay(alignment: .bottom) { presentedConfirmOverlay(inCall: true) }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $appState.showGrokLiveSheet, onDismiss: { appState.liveVoiceSheetDismissed(.grokLive) }) {
            GeminiLiveVoiceSheet(
                controller: appState.grokLiveController,
                jobs: appState.voiceBackgroundJobSupervisor,
                appState: appState,
                engine: .grok,
                waitsToStart: appState.waitingCall?.engine == .grokLive,
                onClose: appState.closeGrokLiveConversation,
                onRetry: { Task { await appState.grokLiveController.start() } }
            )
            .safeAreaInset(edge: .top, spacing: 0) { callTopBanners }
            .overlay(alignment: .bottom) { presentedConfirmOverlay(inCall: true) }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $appState.showLocalLiveSheet, onDismiss: { appState.liveVoiceSheetDismissed(.localLive) }) {
            GeminiLiveVoiceSheet(
                controller: appState.localLiveController,
                jobs: appState.voiceBackgroundJobSupervisor,
                appState: appState,
                engine: .local,
                waitsToStart: appState.waitingCall?.engine == .localLive,
                onClose: appState.closeLocalLiveConversation,
                onRetry: { Task { await appState.localLiveController.start() } }
            )
            .safeAreaInset(edge: .top, spacing: 0) { callTopBanners }
            .overlay(alignment: .bottom) { presentedConfirmOverlay(inCall: true) }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $appState.showGPTLiveSheet, onDismiss: { appState.liveVoiceSheetDismissed(.gptLive) }) {
            GPTLiveVoiceSheet(
                controller: appState.gptLiveController,
                jobs: appState.voiceBackgroundJobSupervisor,
                appState: appState,
                waitsToStart: appState.waitingCall?.engine == .gptLive,
                onClose: appState.closeGPTLiveConversation,
                onRetry: { Task { await appState.gptLiveController.start() } }
            )
            .safeAreaInset(edge: .top, spacing: 0) { callTopBanners }
            .overlay(alignment: .bottom) { presentedConfirmOverlay(inCall: true) }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        // A CarPlay or Watch call stopped until the user allows its
        // provider to hear them: the phone asks (#827).
        .sheet(item: $appState.liveVoiceConsentRequest) { mode in
            LiveVoiceConsentSheet(mode: mode) { allowed in
                if allowed { appState.setLiveVoiceConsent(true, for: mode) }
                appState.liveVoiceConsentRequest = nil
            }
            .foldAwareDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $appState.showVoiceSheet, onDismiss: appState.closeVoiceConversation) {
            VoiceConversationSheet(
                controller: appState.voiceConversationController,
                backgroundJobs: appState.voiceBackgroundJobSupervisor,
                profile: appState.classicCallHeaderProfile,
                chatTitle: appState.chatOnScreenSessionSummary?.title,
                appState: appState,
                onClose: appState.closeVoiceConversation,
                shouldAutoListen: { appState.consumeVoiceSheetAutoListenIfPresenting() },
                modeSwitch: appState.voiceModeSwitch(for: nil),
                approvals: appState.openChatWaitingCards
            )
                .safeAreaInset(edge: .top, spacing: 0) { callTopBanners }
                .overlay(alignment: .bottom) { presentedConfirmOverlay(inCall: true) }
                // What Hermes put on screen (conduit_show), over the conversation.
                .sheet(item: $appState.classicVoiceCard) { card in
                    LiveVoiceScreenCardSheet(title: card.title, markdown: card.markdown, cards: RichCard.cards(card.cards))
                        .environmentObject(appState)
                        .foldAwareDetents([.medium, .large])
                }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $settingsPresentation, onDismiss: {
            appState.isSettingsSheetPresented = false
            Task { await appState.refreshVoiceCapabilities() }
        }) { snapshot in
            SettingsView(
                snapshot: snapshot,
                saveTheme: { appState.themePreference = $0 },
                persistBusyInputMode: { mode in await appState.setBusyInputMode(mode) },
                persistChatResumeBehavior: { appState.setChatResumeBehavior($0) },
                persistChatReturnSurface: { appState.setChatReturnSurface($0) },
                loadProfileSettings: { keys in await appState.loadProfileSettings(keys: keys) },
                persistProfileSetting: { key, value in await appState.setProfileSetting(key, value: value) },
                loadProfileConfigOptions: { await appState.loadProfileConfigOptions() },
                loadProfileModelDefaults: { await appState.loadProfileModelDefaults() },
                persistProfileMainModel: { provider, model, reasoning in
                    await appState.setProfileMainModel(provider: provider, model: model, reasoning: reasoning)
                },
                reconnect: {
                    await appState.reconnect()
                    return appState.isConnected
                },
                disconnect: { appState.disconnect() }
            )
                .presentationDetents([.large])
                .environmentObject(appState)
        }
        // Settings can go with this screen (switching or adding a dashboard
        // swaps in sign-in), and SwiftUI doesn't promise the sheet's
        // onDismiss then. Its flag must not outlive it: it holds back the
        // return surface while it claims a sheet is up.
        .onDisappear {
            appState.isSettingsSheetPresented = false
            // Signed out: the next sign-in is a launch the user chose, not
            // a return to the chat (#1559).
            conversationOnLeave = ""
        }
        // The drawer shell doesn't keep the record current: drop it, so
        // turning V2 back on later doesn't open an old chat.
        .onChange(of: useV2Shell) { _, usesV2 in
            if !usesV2 { conversationOnLeave = "" }
        }
        .background(windowWidthReader)
        .onPreferenceChange(MainViewWindowWidthKey.self) { availableWindowWidth = $0 }
        .onChange(of: isPersistentSidebarActive) { _, persistentActive in
            // Hard invariant: the persistent layout must never coexist with
            // showSidebar == true — that flag suppresses streaming/reasoning
            // publication. A resize, rotation, or the Appearance toggle can
            // activate the persistent layout while the drawer is presented.
            if persistentActive { appState.dismissSidebarDrawer() }
        }
        // Back to the list (V2) or the drawer opening covers the chat: the
        // list reads the catalog again, so a conversation started in that
        // chat, or a turn that ran there, shows without a pull to refresh.
        .onChange(of: appState.showSidebar) { _, covered in
            if covered { appState.refreshCatalogAfterLeavingChat() }
        }
        .task(id: voiceCapabilityRefreshKey) {
            await appState.refreshVoiceCapabilities()
        }
        // Cold launch: MainView first becoming the authenticated surface is
        // the qualifying return. The hook fires once per process (re-login
        // cycles rely on the scene-phase path instead), then any pending
        // request — including one from scene activation — is consumed.
        .task {
            appState.requestPreferredReturnSurfaceForColdLaunch()
            presentPreferredReturnSurfaceIfNeeded()
        }
        .onChange(of: appState.preferredReturnSurfaceRequest) { _, _ in
            presentPreferredReturnSurfaceIfNeeded()
        }
        // A widget's New Chat or Talk asks Settings out of the way
        // (revealChatForWidgetLaunch); the chat it opens must end up on top.
        // The sheet's pages belong to the dashboard it opened on, as the
        // V2 tab's start over on a switch (V2SettingsTab): a switch made
        // under it, by a notification's route, closes it (issue 2016).
        .onChange(of: appState.activeDashboardID) { _, _ in
            shouldPresentSettingsAfterSidebarDismissal = false
            settingsOpensAt = nil
            settingsPresentation = nil
        }
        .onChange(of: appState.settingsDismissRequest) { _, _ in
            // A drawer closing on its way to Settings doesn't open it either.
            shouldPresentSettingsAfterSidebarDismissal = false
            settingsOpensAt = nil
            settingsPresentation = nil
        }
        // ⌘, in the drawer shell, which has no tabs: Settings' sheet. V2
        // selects its tab (V2Shell).
        .onReceive(KeyboardCommands.tabRequests) { tab in
            guard !useV2Shell, tab == .settings, settingsPresentation == nil else { return }
            presentSettings()
        }
        // ⌘/: the list of shortcuts, with nothing else in front. With the
        // list up, the sheet closes itself (KeyboardShortcutsSheet).
        .onReceive(KeyboardCommands.shortcutListRequests) { _ in
            guard !showsKeyboardShortcuts, KeyboardCommands.nothingInFront else { return }
            showsKeyboardShortcuts = true
        }
        .sheet(isPresented: $showsKeyboardShortcuts) {
            KeyboardShortcutsSheet()
        }
        // ⌘K: the command palette, with nothing else in front. With the
        // palette up, it closes itself (CommandPaletteView).
        .onReceive(KeyboardCommands.paletteRequests) { _ in
            guard !showsCommandPalette, KeyboardCommands.nothingInFront else { return }
            KeyboardCommands.paletteShowing = true
            showsCommandPalette = true
        }
        .overlay {
            if showsCommandPalette {
                CommandPaletteView(isShown: $showsCommandPalette)
                    .transition(.opacity)
            }
        }
        .onChange(of: appState.settingsLinkRequest) { _, page in
            // V2 opens the page in its Settings tab (V2Shell).
            guard !useV2Shell, let page else { return }
            appState.settingsLinkRequest = nil
            openSettings(at: page)
        }
        // A file path tapped in a reply: V2 shows a chat's in its
        // Artifacts; a group room (no Artifacts) and the drawer shell
        // show the Folder on its own.
        .onChange(of: appState.workspaceReveal?.id) { _, id in
            guard id != nil, !useV2Shell || appState.activeRoomSurface != nil else { return }
            appState.showWorkspaceSheet = true
        }
        // Half open as a laptop, every sheet's medium detent ends under the
        // crease, keyboard or not (`foldAwareDetents`); outside the sheets
        // above so they read it too.
        .measuresFoldSheetLower()
    }

    /// An in-app settings link (`conduit://settings/calls` or `/voice`, in a reply):
    /// Settings opens at that page. Settings already open stays as it is,
    /// and so does a voice or other sheet: closing a voice sheet ends its
    /// call, and only one sheet shows at a time.
    private func openSettings(at page: ConduitAppLink.SettingsLink) {
        guard settingsPresentation == nil else { return }
        let otherSheetUp = appState.showModelPicker || appState.showContextSheet || appState.showWorkspaceSheet
            || appState.showGatewaySheet || appState.showAgentsSheet || appState.showVoiceSheet
            || appState.showQwenLiveSheet || appState.showGeminiLiveSheet || appState.showGrokLiveSheet || appState.showGPTLiveSheet
            || appState.showLocalLiveSheet
        guard !otherSheetUp else { return }
        // A host without calls (or not heard from yet) has no such page:
        // Settings opens at its start.
        switch page {
        case .calls: settingsOpensAt = appState.supportsHermesCalls ? page : nil
        case .voice, .plugin, .appearance: settingsOpensAt = page
        case .health: settingsOpensAt = appState.showsHealthSettings ? page : nil
        case .location: settingsOpensAt = appState.showsLocationSettings ? page : nil
        case .phone: settingsOpensAt = appState.showsPhoneSettings ? page : nil
        }
        if appState.showSidebar, !isPersistentSidebarActive {
            presentSettingsFromDrawer()
        } else {
            presentSettings()
        }
    }

    /// Ask Hermes About Screen: the screenshot the voice will ask about.
    private var voiceScreenshotBanner: some View {
        ScreenQuestionVoiceBanner(
            screenshot: appState.voiceScreenshot,
            kind: appState.voiceScreenshotKind,
            onDiscard: appState.discardVoiceScreenshot,
            // A photo was taken for the conversation's own chat.
            onNewChat: appState.canMoveVoiceScreenshotToNewChat && appState.voiceScreenshotKind == .screenshot
                ? { Task { await appState.moveVoiceScreenshotToNewChat() } }
                : nil
        )
    }

    /// Routes the sidebar between its two presentations: the existing chat
    /// shell with the modal drawer, or — on wide iPad windows with the
    /// Appearance opt-in — the same SidebarView as a persistent leading
    /// column beside the chat.
    @ViewBuilder
    private var sidebarLayoutContent: some View {
        if useV2Shell {
            // V2 opens on its first tab (Bots, until the user reorders the
            // tabs, issue 2084), or on the chat iOS closed it on in the
            // background (#1559); a chat a
            // notification or widget opens is pushed over it.
            V2Shell(conversationOnLeave: $conversationOnLeave, reopening: conversationToReopen, showsPulse: appState.showsPulseScreen, inboxAvailability: appState.inboxScreenAvailability)
        } else if isPersistentSidebarActive {
            HStack(spacing: 0) {
                SidebarView(
                    onRequestSettings: presentSettingsFromPersistentSidebar,
                    presentation: .persistent
                )
                .frame(width: persistentSidebarWidth)
                // The leading column's share of the window's side insets.
                .environment(\.windowSideInsets, windowSideInsets?.reaching(.leading, width: persistentSidebarWidth))

                // Drags the sidebar's width, as V2's list (#1487).
                ColumnDivider(
                    widths: SidebarLayoutMetrics.persistentSidebarWidths,
                    width: persistentSidebarWidth,
                    room: availableWindowWidth - SidebarLayoutMetrics.minimumChatWidth - 1,
                    columnEdge: .leading,
                    label: AppLocalization.string("Chat list width"),
                    stored: $storedSidebarWidth,
                    live: $draggedSidebarWidth
                )

                chatNavigationContent
                    .environment(\.windowSideInsets, windowSideInsets?.reaching(.trailing, width: availableWindowWidth - persistentSidebarWidth - 1))
            }
        } else {
            chatNavigationContent
                .environment(\.windowSideInsets, windowSideInsets)
        }
    }

    /// The existing chat shell, shared by both sidebar layouts so the drawer
    /// and the persistent column render the identical conversation surface.
    /// Only the drawer affordances (hamburger and left-edge swipe) hide while
    /// the persistent sidebar is visible. An open Group Chat room replaces
    /// the conversation surface wholesale: a room is NOT a session, so this
    /// swap is the entire viewport integration — `ChatView`'s session state
    /// (and the saved `SessionReference`) is untouched by room navigation.
    private var chatNavigationContent: some View {
        NavigationStack {
            ZStack {
                ConduitBackdrop(drifts: true)
                Group {
                    if appState.activeRoomSurface != nil {
                        // Keyed by room: another room starts with its own draft.
                        GroupChatView()
                            .id(appState.activeRoomSurface?.room.roomID)
                    } else {
                        ChatView()
                    }
                }
                // A room's composer rests on an iPhone and stays expanded
                // on a Mac or a wide iPad, as V2's does (#1483).
                .composerLayoutFromWidth()
                // The same readable column as V2's chat on a wide window;
                // the backdrop still fills it.
                .readableChatColumn()
            }
            .windowSideContent()
            .overlay(alignment: .leading) {
                if !isPersistentSidebarActive {
                    EdgePanGesture { appState.showSidebar = true }
                        .frame(width: 25)
                        .ignoresSafeArea()
                }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    // An open room supplies its own leading Leave button; a
                    // second leading control would be ambiguous. The edge
                    // swipe still opens the sidebar.
                    if !isPersistentSidebarActive && appState.activeRoomSurface == nil {
                        Button {
                            appState.showSidebar = true
                        } label: {
                            Image(systemName: "line.3.horizontal")
                                .font(.system(size: 16, weight: .semibold))
                                .frame(width: 40, height: 40)
                        }
                        .conduitGlassControl(cornerRadius: 20, tint: .conduitAccent.opacity(0.10))
                        .accessibilityLabel("Open sessions")
                    }
                }
                // Session-only controls: an open room owns the title and
                // actions (GroupChatView's toolbar), so the session's title,
                // scroll-to-top, and refresh must not act on the hidden
                // conversation behind it.
                if appState.activeRoomSurface == nil {
                    ToolbarItem(placement: .principal) {
                        ChatTitleControl(
                            onRename: { chatTitlePendingRename = $0 },
                            onDelete: { chatTitlePendingDeletion = $0 }
                        )
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            Task { await appState.refreshActiveSession() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 15, weight: .semibold))
                                .rotationEffect(.degrees(appState.isChatRefreshing ? 360 : 0))
                                .animation(
                                    appState.isChatRefreshing
                                        ? .linear(duration: 0.75).repeatForever(autoreverses: false)
                                        : .default,
                                    value: appState.isChatRefreshing
                                )
                                .frame(width: 40, height: 40)
                        }
                        .conduitGlassControl(cornerRadius: 20, tint: .conduitAccent.opacity(0.10))
                        // A New Chat on its way has nothing to refresh yet.
                        .disabled(!appState.isConnected || appState.isChatRefreshing || appState.showsPendingNewChat)
                        .accessibilityLabel("Refresh conversation")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    ConnectionStatusIndicator()
                }
            }
        }
        // A prompt over the chat holds its read clear, and closing it, or a
        // sheet over the chat, clears what came in under it (#1579).
        .onChange(of: chatTitlePendingRename != nil || chatTitlePendingDeletion != nil) { _, covered in
            appState.chatCoveredBySheet = covered
            if !covered { appState.clearShownChatNotifications() }
        }
        .onChange(of: appState.isModalSheetPresented) { _, presented in
            if !presented { appState.clearShownChatNotifications() }
        }
        .onDisappear { appState.chatCoveredBySheet = false }
        // The chat title's menu needs host-owned rename and delete prompts,
        // like the session list's rows.
        .sheet(item: $chatTitlePendingRename) { session in
            RenameSheet.conversation(session) { title in
                Task { await appState.renameSession(session, to: title) }
            }
        }
        .alert("Delete conversation?", isPresented: Binding(
            get: { chatTitlePendingDeletion != nil },
            set: { if !$0 { chatTitlePendingDeletion = nil } }
        )) {
            Button("Delete", role: .destructive) {
                guard let session = chatTitlePendingDeletion else { return }
                chatTitlePendingDeletion = nil
                Task { await appState.deleteSession(session) }
            }
            Button("Cancel", role: .cancel) { chatTitlePendingDeletion = nil }
        } message: {
            Text("This permanently deletes the conversation and cannot be undone.")
        }
        .sheet(isPresented: $appState.showSidebar, onDismiss: presentSettingsAfterSidebarDismissal) {
            SidebarView(onRequestSettings: presentSettingsFromDrawer)
                .environmentObject(appState)
                // No blanket .transaction animation here: forcing one onto
                // every update made the drawer's first layout passes animate,
                // so the glass header and tab bar visibly grew across the
                // screen as the sheet opened. Rows animate via withAnimation.
                .presentationDetents([.large])
        }
    }

    private func presentSettingsFromDrawer() {
        shouldPresentSettingsAfterSidebarDismissal = true
        appState.showSidebar = false
    }

    /// Persistent mode keeps the sidebar visible, so Settings opens directly
    /// instead of waiting for the drawer sheet to dismiss first.
    private func presentSettingsFromPersistentSidebar() {
        presentSettings()
    }

    private func presentSettingsAfterSidebarDismissal() {
        guard shouldPresentSettingsAfterSidebarDismissal else {
            // A link's page belongs to the Settings it opened, not a later one.
            settingsOpensAt = nil
            return
        }
        shouldPresentSettingsAfterSidebarDismissal = false
        presentSettings()
    }

    private func presentSettings() {
        appState.isSettingsSheetPresented = true
        var snapshot = appState.makeSettingsSnapshot()
        snapshot.opensAt = settingsOpensAt
        settingsOpensAt = nil
        settingsPresentation = snapshot
    }

    /// Presents the sessions drawer for a preferred-return-surface request.
    /// Consumption semantics (defer-while-pending, claim-once-per-request,
    /// drop on precedence losers) live in AppState so they survive MainView
    /// teardown; this layer only owns the actual sheet presentation. An
    /// active persistent sidebar already shows Sessions, so the request is
    /// consumed without opening a redundant drawer.
    private func presentPreferredReturnSurfaceIfNeeded() {
        guard appState.claimPreferredReturnSurfacePresentation() else { return }
        guard SidebarLayoutPolicy.shouldPresentDrawerForReturnSurface(
            persistentSidebarActive: isPersistentSidebarActive,
            drawerPresented: appState.showSidebar
        ) else { return }
        appState.showSidebar = true
    }

    /// A call screen's top: the screenshot banner, then calendar changes
    /// Hermes asked for (under the call screen, they were hidden until the
    /// call was minimised), then a notice, such as a tapped notification
    /// that opens when the call ends.
    private var callTopBanners: some View {
        VStack(spacing: 0) {
            voiceScreenshotBanner
            PhoneChangeOverlay(engine: appState.phoneSync)
                .environmentObject(appState)
            NeedsYouBanner(store: appState.needsYou)
                .environmentObject(appState)
            // Only V2 draws notices, as its shell does under the call.
            if useV2Shell, let notice = appState.pinSyncNotice {
                V2NoticeBanner(notice: notice) { appState.dismissPinSyncNotice(notice.id) }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: appState.pinSyncNotice)
    }

    /// The confirmation Hermes is waiting on, answered by tap.
    private func presentedConfirmOverlay(inCall: Bool) -> some View {
        PresentedConfirmOverlay(
            sync: appState.presentedScreens,
            inCall: inCall,
            onAnswer: { prompt, outcome in
                Task { await appState.answerPresentedConfirm(prompt, outcome: outcome, via: .tap) }
            },
            onEdit: inCall ? nil : { prompt in
                Task { await appState.editPresentedConfirm(prompt) }
            },
            // Typed on the panel, so it stays open over a call too.
            onSayInstead: { prompt, text in
                Task { await appState.answerPresentedConfirm(prompt, outcome: .edit, via: .tap, editText: text) }
            },
            otherBot: { appState.presentedConfirmOtherBot($0) },
            answersAloud: { appState.presentedConfirmAnswersAloud($0) }
        )
    }

    private var windowWidthReader: some View {
        GeometryReader { proxy in
            Color.clear.preference(key: MainViewWindowWidthKey.self, value: proxy.size.width)
                .onGeometryChange(for: WindowSideInsets.self) { WindowSideInsets($0.safeAreaInsets, width: $0.size.width) } action: { insets in
                    if windowSideInsets != insets { windowSideInsets = insets }
                }
        }
    }

    private var voiceCapabilityRefreshKey: String {
        "\(appState.isConnected):\(appState.activeProfile)"
    }
}

/// Reports the width of the window hosting MainView so the sidebar layout
/// decision tracks Split View, Stage Manager, and window resizing.
private struct MainViewWindowWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Chat Title

/// The open chat's title. A tap scrolls to the top of the conversation;
/// touch and hold opens the session list's actions for this chat (Rename,
/// Pin, Move to Project, Archive, Delete), so it can be fixed without
/// leaving the chat (#446), cron runs included (#512). A chat without a row of
/// its own (a new chat, a Bot Chat, an offline copy) keeps the plain tap-only
/// title.
struct ChatTitleControl: View {
    @EnvironmentObject var appState: AppState
    let onRename: (SessionSummary) -> Void
    let onDelete: (SessionSummary) -> Void
    /// Plain title without its capsule, for a header that also carries a
    /// subtitle line (V2's link back to a child session's parent).
    var compact = false

    var body: some View {
        if let session = appState.chatOnScreenSessionSummary {
            Menu {
                SessionActionMenuItems(
                    session: session,
                    onRename: { onRename(session) },
                    onDelete: { onDelete(session) }
                )
            } label: {
                titleLabel
            } primaryAction: {
                appState.requestChatScrollToTop()
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            // No large content viewer here: its touch and hold would take
            // the one that opens the conversation actions.
            .accessibilityLabel(appState.displayedChatTitle)
            .accessibilityHint(AppLocalization.string("Scroll to top of conversation. Touch and hold for conversation actions."))
            // VoiceOver may open the menu on activation; the scroll stays
            // reachable as a named action.
            .accessibilityAction(named: Text(AppLocalization.string("Scroll to top of conversation"))) {
                appState.requestChatScrollToTop()
            }
        } else {
            Button {
                appState.requestChatScrollToTop()
            } label: {
                titleLabel
            }
            .buttonStyle(.plain)
            .accessibilityShowsLargeContentViewer { Text(appState.displayedChatTitle) }
            .accessibilityLabel(appState.displayedChatTitle)
            .accessibilityHint(AppLocalization.string("Scroll to top of conversation"))
        }
    }

    @ViewBuilder
    private var titleLabel: some View {
        if compact {
            Text(appState.displayedChatTitle)
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        } else {
            Text(appState.displayedChatTitle)
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .conduitGlassSurface(cornerRadius: 16, tint: .conduitAccent.opacity(0.06))
                // The navigation bar doesn't grow; touch and hold shows it large.
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        }
    }
}

// MARK: - Connection Status

struct ConnectionStatusIndicator: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject var appState: AppState

    /// Grey while a reconnect back in the app is still kept quiet, as the
    /// V2 conversation menu's dot is (#1624).
    private var color: Color {
        if appState.isConnected {
            return .green
        } else if appState.hidesBriefReconnect {
            return .secondary
        } else if appState.showsRecoveringConnection {
            return .orange
        } else {
            return .red
        }
    }

    var body: some View {
        Button {
            Task { await appState.loadGatewayDiagnostics() }
        } label: {
            ZStack {
                Circle()
                    .fill(color)
                    .frame(width: 9, height: 9)
                    .shadow(color: color.opacity(0.75), radius: appState.isConnected ? 5 : 0)
                Circle()
                    .stroke(color.opacity(0.38), lineWidth: 1)
                    .frame(width: 19, height: 19)
            }
            .frame(width: 40, height: 40)
        }
        .conduitGlassControl(cornerRadius: 20, tint: color.opacity(0.10))
        .animation(ConduitMotion.response, value: appState.isConnected)
        .accessibilityLabel(appState.isConnected
            ? AppLocalization.string("Gateway connected")
            : (appState.showsRecoveringConnection ? AppLocalization.string("Reconnecting…") : AppLocalization.string("Gateway disconnected")))
    }
}


// MARK: - Edge Pan Gesture

/// Detects a left-edge pan gesture to open the sidebar.
/// Uses UIScreenEdgePanGestureRecognizer (~20pt edge width) via UIViewRepresentable.
struct EdgePanGesture: UIViewRepresentable {
    var action: () -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let gesture = UIScreenEdgePanGestureRecognizer(
            target: context.coordinator,
            action: #selector(context.coordinator.handle(_:))
        )
        gesture.edges = .left
        gesture.cancelsTouchesInView = false
        view.addGestureRecognizer(gesture)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.action = action
    }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    final class Coordinator {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }

        @objc func handle(_ gesture: UIScreenEdgePanGestureRecognizer) {
            if gesture.state == .began { action() }
        }
    }
}
