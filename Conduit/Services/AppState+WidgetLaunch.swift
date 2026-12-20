import Foundation

extension AppState {
    /// Widget URLs have their own strict parser. A malformed URL in this
    /// namespace is still consumed so it cannot fall through to permissive
    /// app-link parsing.
    func routeWidgetLaunchURL(_ url: URL, origin: NewChatLaunchOrigin = .widget) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "conduit",
              components.host?.lowercased() == "widget" else { return false }
        if let page = LivePagesWidgetLink(url: url) {
            releaseLaunchDashboardChoice(for: "the Live Pages widget")
            livePagesWidgetLink = page
            return true
        }
        // The Pulse widget's tap (issue 2190).
        if let pulse = PulseWidgetLink(url: url) {
            openPulseFromWidget(pulse)
            return true
        }
        // The Inbox widget's report.
        if let inbox = InboxWidgetLink(url: url) {
            openInboxFromWidget(inbox)
            return true
        }
        if NeedsYouWidgetSnapshot.isOpenURL(url) {
            releaseLaunchDashboardChoice(for: "the Needs you widget")
            // A wait on this dashboard won't switch dashboards to dismiss Settings.
            // Clear the covering sheets before presenting the list above them.
            revealChatForWidgetLaunch()
            // sheetAboveAll stacks distinct IDs. Reuse the pending or visible list until dismissal.
            if needsYouWidgetRequest == nil {
                needsYouWidgetRequest = NeedsYouWidgetRequest()
            }
            return true
        }
        guard let link = WidgetLaunchLink(url: url) else { return true }
        cancelChatResumeRestoration()
        // Another combined dashboard's chat opens in place, with no switch
        // (no-switch stage 2).
        if openWidgetChatInPlace(link) {
            revealChatForWidgetLaunch()
            return true
        }
        receiveLaunch(link, origin: origin)
        // A New Chat's chat shows straight away, empty, while it waits for
        // what its launch needs.
        if showsPendingNewChat { revealChatForWidgetLaunch() }
        return true
    }

    /// Hands `link` to the launch coordinator, sent from `origin`. A link
    /// already being carried out goes on as the launch that sent it first,
    /// with that launch's origin: a widget's New Chat that a shortcut repeats
    /// keeps its keyboard down, and the shortcut's keeps it up the other way
    /// round (#2863's review). False when it went on as that earlier launch.
    @discardableResult
    func receiveLaunch(_ link: WidgetLaunchLink, origin: NewChatLaunchOrigin) -> Bool {
        let previous = newChatLaunchOrigin
        newChatLaunchOrigin = origin
        let draftID = origin == .app && link.action == .newChat ? newChatModelDraft?.id : nil
        guard widgetLaunchCoordinator.receive(link, modelDraftID: draftID) else {
            // A Voice Message repeating a New Chat still being made records
            // in that chat: the chat is the same, and recording is what was
            // asked for last (issue 3826). Not when that launch brings text
            // of its own (a link's, a shared draft's): the chat opens with
            // that text, as it was going to, and records nothing (issue 4356).
            if origin != .voiceMessage || newChatLaunchBringsText(link) { newChatLaunchOrigin = previous }
            return false
        }
        return true
    }

    /// Whether the launch carrying `link` puts text of its own in the chat
    /// it opens: a `conduit://new` link with text, or a shared draft.
    func newChatLaunchBringsText(_ link: WidgetLaunchLink) -> Bool {
        if let launch = newChatLinkLaunch, launch.link == link, !launch.request.text.isEmpty { return true }
        return sharedDraftLaunch?.link == link
    }

    /// The New Chat shortcut (Siri, Shortcuts, the Action Button; issue
    /// 2860): a widget's New Chat on the dashboard in use, for the profile
    /// asked for or the one on screen, that opens with the keyboard up.
    /// False when there's no dashboard to start it on (Conduit shows its
    /// sign-in instead).
    @discardableResult
    func startNewChatFromShortcut(profile: String?) -> Bool {
        guard let link = newChatShortcutLaunchLink(profile: profile) else { return false }
        return routeWidgetLaunchURL(link.url, origin: .shortcut)
    }

    /// The Voice Message control and Start Voice Message (issue 3826): the
    /// New Chat shortcut's launch, whose chat records a voice message once
    /// it's open instead of bringing the keyboard up. False when there's no
    /// dashboard to start it on.
    @discardableResult
    func startVoiceMessageFromShortcut(profile: String?) -> Bool {
        guard let link = newChatShortcutLaunchLink(profile: profile) else { return false }
        return routeWidgetLaunchURL(link.url, origin: .voiceMessage)
    }

    /// The new chat a Voice Message launch made records at once, as a tap
    /// on the composer's mic does: Stop, listen back and Send, or throw it
    /// away. Nothing goes until the person sends it. Only the chat the
    /// launch made, still on screen; a recording already running elsewhere
    /// is left alone.
    func startVoiceMessageInNewChat(recorder: VoiceMessageRecorder = .shared) {
        guard let created = shownChat.newChatOpenedSessionID else { return }
        Task {
            // Checked when the task runs: another chat opened in between
            // keeps its own composer.
            guard activeSessionId == created, !recorder.isActive else { return }
            await startVoiceMessage(recorder: recorder)
        }
    }

    /// The New Chat shortcut's launch for `profile`: a widget's New Chat on
    /// the dashboard in use. Nil with no dashboard to start it on.
    func newChatShortcutLaunchLink(profile: String?) -> WidgetLaunchLink? {
        // Another combined dashboard's profile ("New Atlas chat") starts it
        // there, the widget's New Chat switching as it does for a far
        // workspace.
        let parts = profile.map { ConduitProfileEntity.parts(of: $0) }
        let asked = parts?.profile.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let dashboardID = parts?.dashboardID ?? activeDashboardID else { return nil }
        return WidgetLaunchLink(
            action: .newChat,
            workspace: WidgetWorkspaceID(dashboardID: dashboardID, profile: asked.isEmpty ? activeProfile : asked),
            reference: nil
        )
    }

    func prepareWidgetLaunch(_ link: WidgetLaunchLink, lease: WidgetLaunchLease) async -> WidgetLaunchOutcome {
        guard lease.isCurrent else { return .deferred }
        guard widgetForegroundReady else { return .deferred }
        if link.action == .open, link.workspace == nil { return .handled }
        guard let workspace = link.workspace else { return .failed(AppLocalization.string("WidgetLaunch.WorkspaceUnavailable")) }
        guard savedDashboardRegistry.dashboard(with: workspace.dashboardID) != nil else {
            return .failed(AppLocalization.string("WidgetLaunch.WorkspaceUnavailable"))
        }
        if isVoiceCallInProgress {
            guard link.action == .open,
                  workspace.dashboardID == activeDashboardID,
                  workspace.profile == activeProfile else {
                return .failed(AppLocalization.string("End the call to open a chat in another workspace."))
            }
            return .handled
        }

        if workspace.dashboardID != activeDashboardID {
            await switchDashboard(to: workspace.dashboardID, widgetLease: lease)
            guard lease.isCurrent else { return .deferred }
            guard activeDashboardID == workspace.dashboardID else {
                return showLogin ? .failed(AppLocalization.string("WidgetLaunch.WorkspaceUnavailable")) : .deferred
            }
        } else if !isConnected && !isConnecting {
            await switchDashboard(to: workspace.dashboardID, widgetLease: lease)
            guard lease.isCurrent else { return .deferred }
        }
        guard activeDashboardID == workspace.dashboardID else {
            return .failed(AppLocalization.string("WidgetLaunch.WorkspaceUnavailable"))
        }
        if showLogin, widgetAwaitingInteractiveAuthenticationDashboardID == workspace.dashboardID {
            return .deferred
        }
        guard isConnected else {
            return isConnecting ? .deferred : .failed(AppLocalization.string("WidgetLaunch.WorkspaceUnavailable"))
        }
        guard profiles.contains(where: { $0 == workspace.profile })
                || workspace.profile == "default"
                || workspace.profile == defaultProfileName else {
            return widgetSettledCatalogOwner == nil
                ? .deferred
                : .failed(AppLocalization.string("WidgetLaunch.WorkspaceUnavailable"))
        }
        if activeProfile != workspace.profile {
            let switched = await switchProfileForWidget(to: workspace.profile, lease: lease)
            guard lease.isCurrent else { return .deferred }
            guard switched, activeProfile == workspace.profile else {
                return .failed(AppLocalization.string("WidgetLaunch.WorkspaceUnavailable"))
            }
        }
        guard lease.isCurrent else { return .deferred }
        lease.bindTargetOwnership { [weak self] in
            self?.activeDashboardID == workspace.dashboardID && self?.activeProfile == workspace.profile
        }
        if link.action != .open, widgetSettledCatalogOwner != workspace {
            // The link itself cancels the launch or return-to-app sync that
            // would have read this catalog (routeWidgetLaunchURL), and a
            // cancelled sync drops the rows it fetched. Read it here rather
            // than wait for a load nothing else starts.
            await loadSessionsForWidgetLaunch()
            guard lease.isCurrent else { return .deferred }
            if widgetSettledCatalogOwner != workspace { return .deferred }
        }
        if link.action == .resume, let reference = link.reference, reference.kind == .dashboard {
            guard widgetSettledCatalogOwner == workspace else { return .deferred }
            guard activeProfileSessions.contains(where: { $0.id == reference.sessionID
                || $0.alternateIds.contains(reference.sessionID)
                || $0.storedSessionId == reference.sessionID }) else {
                return .failed(AppLocalization.string("WidgetLaunch.ConversationUnavailable"))
            }
        }
        return .handled
    }

    func performWidgetLaunch(_ link: WidgetLaunchLink, lease: WidgetLaunchLease) async -> WidgetLaunchOutcome {
        guard lease.isCurrent else { return .deferred }
        if link.action == .open { return .handled }
        guard let workspace = link.workspace,
              activeDashboardID == workspace.dashboardID,
              activeProfile == workspace.profile else {
            return .failed(AppLocalization.string("WidgetLaunch.WorkspaceUnavailable"))
        }
        revealChatForWidgetLaunch()
        switch link.action {
        case .open:
            return .handled
        case .newChat:
            let previous = activeSessionId
            let created = await createNewSession(widgetLease: lease, modelDraftID: lease.modelDraftID)
            guard lease.isCurrent else { return .deferred }
            return created != nil && activeSessionId == created && activeSessionId != previous
                ? .handled
                : .failed(AppLocalization.string("WidgetLaunch.ConversationUnavailable"))
        case .resume:
            guard let reference = link.reference else {
                return .failed(AppLocalization.string("WidgetLaunch.ConversationUnavailable"))
            }
            return await openWidgetConversation(reference, workspace: workspace, lease: lease)
        case .talk:
            return await openWidgetVoice(workspace: workspace, lease: lease)
        }
    }

    /// The chat a widget opens has to be what's on screen. The Sessions
    /// drawer (left open, or put up as the return surface before the link
    /// arrived) and the chat's own sheets would otherwise cover the new or
    /// resumed chat, and Talk's call screen would open over a list. Voice
    /// and Live sheets stay: one up is a call in progress, which prepare
    /// already refuses for anything but a plain open. This runs before the
    /// outcome is known on purpose: Talk's call screen can't present over
    /// them, and a launch that fails reports it over the chat. A call
    /// screen up early for its launch (Talk, Siri) needs the same room.
    func revealChatForWidgetLaunch() {
        dismissSidebarDrawer()
        requestSettingsDismissal()
        showModelPicker = false
        showContextSheet = false
        sessionUsageTarget = nil
        showWorkspaceSheet = false
        showGatewaySheet = false
        showAgentsSheet = false
        dismissChatCallTranscript()
    }
}
