//
//  ConduitApp.swift
//  Conduit — native SwiftUI iOS client for Hermes Agent
//
//  Created by Hermes Agent (Furina) — July 2026
//  This is a NATIVE SwiftUI app, not a React Native port.
//

import Combine
import SwiftUI
import TipKit
import UIKit
import UserNotifications
import os

private let backgroundPushLogger = Logger(subsystem: "com.milim.relay", category: "BackgroundPush")

final class ConduitAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    // Portrait on an iPhone, but for a bot's screen in full screen.
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { InterfaceOrientationGate.supported }
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // A freeze saves what the chat did just before (#1533).
        MainThreadHangWatchdog.shared.start()
        UNUserNotificationCenter.current().delegate = self
        // A "Hermes wants to talk" notification's Talk button (#449), a
        // Pulse push's Quiet for today, and an approval's Approve, Reject
        // and Review (issue 3548).
        NotificationCategories.register()
        // Bots Home's tip (BotsHomeGesturesTip), hidden in UI tests and
        // the App Store screenshots.
        if BotsHomeGesturesTip.hiddenForTesting {
            Tips.hideAllTipsForTesting()
        }
        try? Tips.configure()
        // Set up before launch returns: a call the Apple Watch starts can
        // launch Conduit in the background, and its message waits on this.
        MainActor.assumeIsolated {
            // A launch in the background (a push, the Watch, a place or
            // Health data) keeps its sign-in's own start in Last
            // connection, also when it is opened within the launch's 20 s:
            // nobody waited for it then.
            AppStateRuntimeRegistry.shared.appState.noteLaunchState(application.applicationState)
            // Low Power Mode and Low Data Mode stretch every poll.
            DeviceConditionsMonitor.shared.start()
            WatchVoiceLink.shared.activate()
            // The New Chat control (Control Center, the Lock Screen, the
            // Action Button; issue 2860) runs its intent here.
            NewChatControlRequests.handler = {
                _ = AppStateRuntimeRegistry.shared.appState.startNewChatFromShortcut(profile: nil)
            }
            // The Talk and Voice Message controls (issue 3826): Talk starts
            // a voice conversation as Talk to Conduit does, in the profile
            // its rule picks; Voice Message opens a new chat recording one.
            TalkControlRequests.talk = {
                PendingVoiceIntentStore.shared.enqueue(PendingVoiceLaunchPolicy.makeSiriPendingIntent(profile: nil))
            }
            TalkControlRequests.voiceMessage = {
                AppStateRuntimeRegistry.shared.appState.startVoiceMessageFromShortcut(profile: nil)
            }
            // Calls from Hermes ring through PushKit (#449): a call that
            // launched Conduit is delivered once the registry is up.
            HermesNativeCalls.shared.activate()
            // Registered again because the relay forgot this iPhone: this
            // dashboard's profiles pair with it now, as turning
            // notifications on does.
            PushNotificationService.shared.onRegisteredAgain = {
                await AppStateRuntimeRegistry.shared.appState.refreshNotifierPluginStatus()
            }
            // The relay needs this launch's push token if it changed.
            PushNotificationService.shared.refreshDeviceTokenAtLaunch()
            // Apple Health wakes Conduit when shared data changes, and a
            // background refresh catches up.
            AppState.registerHealthSyncTask()
            if HealthSyncPreferences.load().isOn {
                AppStateRuntimeRegistry.shared.appState.resumeHealthSyncAtLaunch()
            }
            // Saved places, visits and significant moves relaunch Conduit
            // in the background: their monitors are set up again before
            // launch returns so the event that woke it arrives.
            let location = LocationSharingController.shared
            if location.settings.isOn || location.configUnreadable {
                AppStateRuntimeRegistry.shared.appState.activateLocationSharing()
            }
            // Without background sharing the location monitor has no token
            // to report: say so, so a token the relay still holds is cleared
            // (notifier #287). An unreadable config says nothing yet.
            if !location.settings.background, !location.configUnreadable {
                PushNotificationService.shared.updateLocationToken(nil)
            }
            // Calendar, reminders and phone status: a background refresh, and
            // the calendar changing while Conduit runs.
            AppState.registerPhoneSyncTask()
            if PhoneSyncPreferences.load().isOn {
                AppStateRuntimeRegistry.shared.appState.resumePhoneSyncAtLaunch()
            }
            // Lock Screen progress of a turn sent before a relaunch (#605):
            // the chat's stream can still update and end it. And the cards
            // the relay starts for turns sent from the computer (#3605),
            // which can launch Conduit in the background.
            LiveTurnActivities.shared?.activate()
            // Hermes dictations whose words never came, from this run's
            // predecessor too: offered in the composer for Retry.
            Task { await DictationClipInbox.shared.load() }
        }
        Task.detached(priority: .background) {
            // Not the files a kept draft still holds.
            let keptDrafts = await MainActor.run { AppStateRuntimeRegistry.shared.appState.composerDraftStore.stagedFileNames }
            AttachmentStaging.sweepStaleFiles(keeping: keptDrafts)
            // Unsent voice messages past two weeks, and recordings Conduit
            // ended before they stopped (issue 4223).
            KeptVoiceMessageStore.shared.prune()
        }
        // iOS's daily usage and hang reports, kept on this device for
        // Diagnostics & logs. Subscribes on its own background queue.
        MetricKitReports.shared.start()
        // A guest's is opened by its tap (didReceive), never as a dashboard's. Read without using it up.
        if let payload = launchOptions?[.remoteNotification] as? [AnyHashable: Any],
           case .other = GuestNotifications.tap(userInfo: payload, guests: GuestNotifications.guestRecords(), seen: E2ESeenStore(url: nil)) {
            Task { @MainActor in
                PushNotificationService.shared.receiveNotificationPayload(payload)
            }
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in
            PushNotificationService.shared.didReceiveDeviceToken(deviceToken)
        }
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        if let nonce = PushNotificationService.tokenChallenge(in: userInfo) {
            Task { @MainActor in
                PushNotificationService.shared.receiveTokenChallenge(nonce)
                completionHandler(.noData)
            }
            return
        }
        if NotificationClearTarget.isClearPush(userInfo) {
            Task { @MainActor in
                let removed = await AppStateRuntimeRegistry.shared.appState.handleNotificationClearPush(userInfo)
                completionHandler(removed ? .newData : .noData)
            }
            return
        }
        if NotificationE2E.routingStub(userInfo)?["type"] as? String == "response.ready" {
            Task { @MainActor in
                guard application.applicationState == .background,
                      let target = PushNotificationService.parseNotificationTarget(from: userInfo) else {
                    completionHandler(.noData)
                    return
                }
                completionHandler(await AppStateRuntimeRegistry.shared.appState.prefetchBackgroundReply(target))
            }
            return
        }
        guard AppState.isPhoneChangesPush(userInfo) else {
            backgroundPushLogger.info("Background push that isn't a phone.changes push: nothing to do")
            completionHandler(.noData)
            return
        }
        Task { @MainActor in
            let outcome = await AppStateRuntimeRegistry.shared.appState.handlePhoneChangesPush(userInfo)
            switch outcome {
            case .synced?: completionHandler(.newData)
            case .failed?: completionHandler(.failed)
            default: completionHandler(.noData)
            }
        }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in
            PushNotificationService.shared.didFailToRegister(error)
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let request = response.notification.request
        // A guest's reminder that calls (stage 5): Answer and a tap open it, Decline is done from here. One
        // that's over, or whose sharing is, opens as any guest notification does.
        if request.trigger is UNPushNotificationTrigger, response.actionIdentifier != UNNotificationDismissActionIdentifier,
           let tap = GuestNotifications.ringTap(content: request.content) {
            let action = response.actionIdentifier
            if action == GuestRingNotifications.declineActionIdentifier {
                Task { @MainActor in
                    await GuestApp.shared.reminderCalls.decline(tap)
                    completionHandler()
                }
                return
            }
            let answers = action == GuestRingNotifications.answerActionIdentifier
            if answers || tap.ring.isRinging(at: Date()) {
                Task { @MainActor in
                    // An older tap, a dashboard's or a guest's, mustn't open over it later. An open chat stays.
                    PushNotificationService.shared.standDownWaitingTap { HermesNativeCalls.shared.isAnswered($0) }
                    GuestApp.shared.dropWaitingTap()
                    if !GuestApp.shared.reminderCalls.open(tap, answer: answers) {
                        GuestApp.shared.open(GuestRoute(owner: tap.owner, bot: nil, chat: nil))
                    }
                    completionHandler()
                }
                return
            }
        }
        // Decline on one that can't be read: tried again in case it's only too early. It opens nothing, and
        // is no dashboard's either.
        if response.actionIdentifier == GuestRingNotifications.declineActionIdentifier {
            let userInfo = request.content.userInfo
            Task { @MainActor in
                await GuestApp.shared.reminderCalls.decline { GuestNotifications.ringTap(userInfo: userInfo) }
                completionHandler()
            }
            return
        }
        // A guest's notification (guest access stage 3) opens the guest chat it's for, never a
        // dashboard: no launch dashboard pick, and no dashboard routing.
        if request.trigger is UNPushNotificationTrigger, response.actionIdentifier != UNNotificationDismissActionIdentifier {
            let userInfo = request.content.userInfo
            let tap = GuestNotifications.tap(userInfo: userInfo, guests: GuestNotifications.guestRecords())
            // Only a plain tap or a ring's Answer waits for the Keychain: a dashboard's Approve or
            // Quiet for today has little time.
            let opensHere: Bool
            switch tap {
            case .guest: opensHere = true
            case .unreadable:
                opensHere = [UNNotificationDefaultActionIdentifier, GuestRingNotifications.answerActionIdentifier].contains(response.actionIdentifier)
            case .other: opensHere = false
            }
            if opensHere {
                // A ring that can't be read yet is still answered once it can.
                let ringAnswer = response.actionIdentifier == GuestRingNotifications.answerActionIdentifier
                var waitsToRing = false
                if case .unreadable = tap { waitsToRing = request.content.categoryIdentifier == GuestRingNotifications.categoryIdentifier }
                let ringWaits = waitsToRing
                let isSilent = request.content.sound == nil
                Task { @MainActor in
                    let openChat: @MainActor (Int) -> Void = { tries in GuestApp.shared.openTapped(
                        first: tap,
                        tries: tries,
                        read: { GuestNotifications.tap(userInfo: userInfo, guests: GuestNotifications.guestRecords()) },
                        guest: { PushNotificationService.shared.standDownWaitingTap { HermesNativeCalls.shared.isAnswered($0) } },
                        other: {
                            // A dashboard's after all: as its tap below.
                            let appState = AppStateRuntimeRegistry.shared.appState
                            appState.releaseLaunchDashboardChoice(for: "a notification")
                            guard AppState.isPhoneChangesPush(userInfo) else {
                                PushNotificationService.shared.receiveNotificationPayload(userInfo)
                                return
                            }
                            PushNotificationService.shared.standDownWaitingCallTap { HermesNativeCalls.shared.isAnswered($0) }
                            Task { await appState.handlePhoneChangesPush(userInfo) }
                        }) }
                    if ringWaits {
                        GuestApp.shared.openRingTapped(
                            answer: ringAnswer,
                            read: { GuestNotifications.ringTap(userInfo: userInfo, isSilent: isSilent) },
                            opened: { PushNotificationService.shared.standDownWaitingTap { HermesNativeCalls.shared.isAnswered($0) } },
                            otherwise: { openChat(1) })
                    } else {
                        openChat(GuestApp.tapReadTries)
                    }
                    completionHandler()
                }
                return
            }
        }
        // Something of a dashboard's was tapped after a guest's: that one wins. Not for a button done in
        // the background, or a tap that shows nothing here.
        if response.actionIdentifier != UNNotificationDismissActionIdentifier,
           response.actionIdentifier != PulseNotifications.quietTodayActionIdentifier,
           !ApprovalNotifications.isAnswerAction(response.actionIdentifier),
           request.identifier != MapsNavigator.notificationIdentifier,
           !request.identifier.hasPrefix(ShareDraftInbox.notificationIdentifierPrefix) {
            Task { @MainActor in GuestApp.shared.standDownTap() }
        }
        // Ask Which Dashboard at Launch (#1908): whatever a tapped
        // notification or its button does next needs Hermes, so a launch
        // waiting for a dashboard pick signs in for it. Not for a dismissal,
        // or directions that only open Maps.
        if response.actionIdentifier != UNNotificationDismissActionIdentifier,
           request.identifier != MapsNavigator.notificationIdentifier {
            Task { @MainActor in
                AppStateRuntimeRegistry.shared.appState.releaseLaunchDashboardChoice(for: "a notification")
            }
        }
        // Quiet for today on a Pulse push: done in the background, on the
        // dashboard the push came from. One that couldn't be done there (no
        // connection in time, or the push is from another dashboard) says
        // so, and that notification's tap tries again with Conduit open.
        if response.actionIdentifier == PulseNotifications.quietTodayActionIdentifier {
            let userInfo = request.content.userInfo
            Task { @MainActor in
                let target = PushNotificationService.shared.pulseQuietTarget(userInfo)
                var quiet = false
                if let target {
                    // In the background: never switches dashboards, and the
                    // wait and the request fit the time iOS gives a tap
                    // with room left to post the retry.
                    quiet = await AppStateRuntimeRegistry.shared.appState.quietPulseForToday(
                        target, switching: false, wait: .seconds(8), timeoutMilliseconds: 8_000)
                }
                if !quiet {
                    try? await UNUserNotificationCenter.current().add(PulseNotifications.retryRequest(target: target))
                }
                completionHandler()
            }
            return
        }
        // Approve or Reject on an approval push (issue 3548) or a
        // confirmation's (issue 5409), here or on the Watch: answered in the
        // background, on the dashboard the push came from. One that didn't
        // go says why, and that notification's tap opens the approval.
        if ApprovalNotifications.isAnswerAction(response.actionIdentifier) {
            let userInfo = request.content.userInfo
            let approve = response.actionIdentifier == ApprovalNotifications.approveActionIdentifier
            Task { @MainActor in
                let target = PushNotificationService.shared.approvalAnswerTarget(userInfo, approve: approve)
                var outcome = ApprovalAnswerOutcome.unavailable
                if let target {
                    // The connection's wait and the host's wait for Hermes
                    // fit the time iOS gives a tap, with room left to post.
                    outcome = await AppStateRuntimeRegistry.shared.appState.answerApprovalFromNotification(
                        target, approve: approve, wait: .seconds(6), timeoutMilliseconds: 14_000)
                }
                if let notSent = ApprovalNotifications.notSentRequest(outcome, approve: approve,
                                                                      sessionID: target?.sessionID, push: userInfo) {
                    try? await UNUserNotificationCenter.current().add(notSent)
                }
                completionHandler()
            }
            return
        }
        if request.identifier.hasPrefix(ApprovalNotifications.notSentIdentifierPrefix),
           !(request.trigger is UNPushNotificationTrigger) {
            let push = ApprovalNotifications.notSentPush(request.content.userInfo)
            Task { @MainActor in
                // Opens the approval, or a confirmation's panel, as a tap on its push would.
                if let push, AppState.isPhoneChangesPush(push) {
                    PushNotificationService.shared.standDownWaitingCallTap { HermesNativeCalls.shared.isAnswered($0) }
                    await AppStateRuntimeRegistry.shared.appState.openPhoneChangesPush(push)
                } else if let push { PushNotificationService.shared.receiveNotificationPayload(push) }
                completionHandler()
            }
            return
        }
        if request.identifier == PulseNotifications.retryIdentifier, !(request.trigger is UNPushNotificationTrigger) {
            let target = PulseNotifications.retryTarget(request.content.userInfo)
            Task { @MainActor in
                let app = AppStateRuntimeRegistry.shared.appState
                completionHandler()
                // A push Conduit couldn't place: the Pulse screen, where Quiet
                // for today is a tap away, rather than a guess at its host.
                guard let target else {
                    app.openPulse(card: nil)
                    return
                }
                // Conduit is open: a push from another saved dashboard switches to it, as a tap on it would.
                let quiet = await app.quietPulseForToday(target, switching: true, wait: .seconds(20))
                // The Pulse screen shows it quiet, or offers Quiet for today
                // again; only the Pulse of the dashboard the push came from.
                if quiet || app.pulseQuietOwnership(target) == .route {
                    app.openPulse(card: nil)
                }
                await PulseNotifications.sayNotQuiet(quiet, target: target)
            }
            return
        }
        // "Draft ready in Conduit" from the share sheet (#812): coming to the
        // front picks the draft up; one already on screen takes it now.
        if request.identifier.hasPrefix(ShareDraftInbox.notificationIdentifierPrefix), !(request.trigger is UNPushNotificationTrigger) {
            Task { @MainActor in
                AppStateRuntimeRegistry.shared.appState.sharedDraftWasStaged()
                completionHandler()
            }
            return
        }
        // Only the notification Conduit posted itself, never a push carrying the key.
        if request.identifier == MapsNavigator.notificationIdentifier, !(request.trigger is UNPushNotificationTrigger),
           let maps = MapsNavigator.url(fromNotification: request.content.userInfo) {
            // Directions Conduit couldn't open from the background: done once Maps opened.
            Task { @MainActor in
                _ = await UIApplication.shared.open(maps)
                completionHandler()
            }
            return
        }
        Task { @MainActor in
            if AppState.isPhoneChangesPush(request.content.userInfo) {
                // A calendar change or a confirmation Hermes asked for: its
                // card or panel shows once fetched, never an older call.
                if response.actionIdentifier != UNNotificationDismissActionIdentifier {
                    PushNotificationService.shared.standDownWaitingCallTap { HermesNativeCalls.shared.isAnswered($0) }
                    await AppStateRuntimeRegistry.shared.appState.openPhoneChangesPush(request.content.userInfo)
                } else {
                    await AppStateRuntimeRegistry.shared.appState.handlePhoneChangesPush(request.content.userInfo)
                }
            } else if request.trigger is UNPushNotificationTrigger {
                // Reply's words (issue 3607) ride the route that opens the chat.
                let reply = response.actionIdentifier == ChatReplyNotifications.replyActionIdentifier
                    ? ChatReplyNotifications.replyText((response as? UNTextInputNotificationResponse)?.userText) : nil
                PushNotificationService.shared.receiveNotificationPayload(request.content.userInfo, reply: reply)
            } else {
                // Conduit posts only "Hermes wants to talk" and missed calls
                // itself (#449). A missed call's Open Chat opens its chat
                // with no call; its Call Back and a tap call back.
                PushNotificationService.shared.receiveLocalCallNotification(
                    request.content.userInfo,
                    opensChatOnly: response.actionIdentifier == HermesCallNotifications.openChatActionIdentifier
                )
            }
            completionHandler()
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // The active conversation is already visible while Conduit is in the
        // foreground. Keep remote pushes quiet here and reserve banners/sound
        // for when the app is not being actively used. A call from Hermes
        // (#449) still shows: it asks for the user, wherever they are.
        // A calendar change Hermes asked for while Conduit is open: fetch it
        // and show its card in the app instead of a banner.
        if AppState.isPhoneChangesPush(notification.request.content.userInfo) {
            let userInfo = notification.request.content.userInfo
            Task { @MainActor in
                await AppStateRuntimeRegistry.shared.appState.handlePhoneChangesPush(userInfo)
            }
            completionHandler([])
            return
        }
        // A draft shared while Conduit is on screen opens in it: no banner.
        if notification.request.identifier.hasPrefix(ShareDraftInbox.notificationIdentifierPrefix),
           !(notification.request.trigger is UNPushNotificationTrigger) {
            Task { @MainActor in
                AppStateRuntimeRegistry.shared.appState.sharedDraftWasStaged()
            }
            completionHandler([])
            return
        }
        // Directions to tap: posted from the background, kept if Conduit
        // came to the front before it showed.
        if notification.request.identifier == MapsNavigator.notificationIdentifier {
            completionHandler([.banner, .list, .sound])
            return
        }
        if HermesCallNotifications.isCallCategory(notification.request.content.categoryIdentifier) {
            completionHandler([.banner, .list, .sound])
            return
        }
        // A guest's reminder that calls: Conduit in front rings itself, so no second sound, but its Answer and
        // Decline stay within reach (behind a sign-in, or once Conduit is left).
        if notification.request.content.categoryIdentifier == GuestRingNotifications.categoryIdentifier {
            let content = notification.request.content
            let tap = GuestNotifications.ringTap(content: content)
            // No longer that owner's guest: nothing is left to answer, so no sound either.
            let isOver = tap == nil && GuestNotifications.ringHasNoGuest(userInfo: content.userInfo, guests: GuestNotifications.guestRecords())
            Task { @MainActor in
                completionHandler(GuestReminderCalls.presentation(inUse: tap.map { GuestApp.shared.reminderCalls.offer($0) } ?? isOver))
            }
            return
        }
        // Quiet for today, or an approval's answer, that couldn't be done in
        // the background says so wherever the user is.
        if notification.request.identifier == PulseNotifications.retryIdentifier
            || notification.request.identifier.hasPrefix(ApprovalNotifications.notSentIdentifierPrefix),
           !(notification.request.trigger is UNPushNotificationTrigger) {
            completionHandler([.banner, .list])
            return
        }
        // A step's timer from a rich card rings wherever the user is.
        if notification.request.identifier.hasPrefix(RichStepsMemory.notificationPrefix) {
            completionHandler([.banner, .list, .sound])
            return
        }
        // An invite to a room waits on the user, so it shows here too, and
        // Group Chats reads the invites again.
        if PushNotificationService.isRoomInvitePush(notification.request.content.userInfo) {
            Task { @MainActor in
                await AppStateRuntimeRegistry.shared.appState.refreshLinkedRoomInvites()
            }
            completionHandler([.banner, .list, .sound])
            return
        }
        // A feed's report shows here too, and the Inbox reads its feeds again.
        if PushNotificationService.isFeedReportPush(notification.request.content.userInfo) {
            Task { @MainActor in
                await AppStateRuntimeRegistry.shared.appState.refreshFeeds()
            }
            completionHandler([.banner, .list, .sound])
            return
        }
        // A push while Conduit is open may be a wait in another chat: the
        // Needs you list reads now, and its banner shows instead (#1705).
        if notification.request.trigger is UNPushNotificationTrigger {
            // A Pulse push's urgent and due count is noted already, but iOS
            // leaves the icon alone for a push it doesn't show.
            let isPulse = AppIconBadge.isPulse(userInfo: notification.request.content.userInfo)
            Task { @MainActor in
                let appState = AppStateRuntimeRegistry.shared.appState
                appState.noteNeedsYouPush()
                if isPulse, AppIconBadge.mode == .urgent { appState.scheduleAppIconBadgeRefresh() }
            }
        }
        // An approval one of your agents waits for in a room someone else
        // hosts has no chat to show in, so it shows here too, once the
        // approvals say it's one of theirs (read then, up to 2 s, since
        // the banner waits on it).
        let userInfo = notification.request.content.userInfo
        Task { @MainActor in
            let appState = AppStateRuntimeRegistry.shared.appState
            if appState.canAnswerRoomApprovals,
               let target = PushNotificationService.parseNotificationTarget(from: userInfo),
               target.dashboardID == nil || target.dashboardID == appState.activeDashboardID,
               case .approval(let sessionKey, _, _) = target.decision,
               await appState.roomApproval(
                   matching: [sessionKey, target.durableSessionID, target.sessionId].compactMap { $0 },
                   timeoutMilliseconds: RoomApprovalsClient.presentationReadTimeoutMilliseconds
               ) != nil {
                completionHandler([.banner, .list, .sound])
            } else {
                completionHandler([])
            }
        }
    }
}

@main
struct ConduitApp: App {
    @UIApplicationDelegateAdaptor(ConduitAppDelegate.self) private var appDelegate
    /// Resolved through the process-wide registry (NOT created directly) so a
    /// CarPlay-first launch — where the CarPlay scene connects before any
    /// phone scene renders — binds the exact same AppState instance this
    /// SwiftUI surface adopts, whichever surface needs it first.
    @StateObject private var appState = AppStateRuntimeRegistry.shared.appState
    @ObservedObject private var notifications = PushNotificationService.shared
    @ObservedObject private var pendingVoiceIntents = PendingVoiceIntentStore.shared
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    /// The accent picked in Settings > Appearance (#697).
    @AppStorage(ConduitAccent.storageKey) private var accentChoice = ConduitAccent.defaultValue
    /// A chat another app asked to open (`conduit://session/<id>`), held
    /// until Hermes is connected: a cold launch opens it once connecting
    /// finishes instead of failing against an empty session list.
    @State private var pendingExternalLink: ConduitAppLink?

    var body: some Scene {
        // Multi-scene support is enabled in the manifest so the CarPlay
        // CPTemplateApplicationScene can coexist with the phone scene
        // (Apple: the flag governs ALL scene creation). SwiftUI's singleton
        // `Window` scene — the ideal foreground counterpart — is
        // iOS-unavailable (macOS 13+/visionOS only), so the phone surface
        // stays a `WindowGroup` and duplicate iPad windows are closed by the
        // RootView first-window guard instead: never an iPad multi-window
        // product.
        WindowGroup(id: "conduit-primary") {
#if DEBUG
            // The fixture is compiled out of release builds, so the launch
            // argument branch must be too.
            if ProcessInfo.processInfo.arguments.contains(SelectionFixtureView.launchArgument) {
                SelectionFixtureView()
            } else if StudioFilesFixtureView.isEnabled {
                StudioFilesFixtureView()
                    .environmentObject(appState)
            } else if WorkspaceDraftFixtureView.isEnabled {
                WorkspaceDraftFixtureView()
            } else {
                rootContent
            }
#else
            rootContent
#endif
        }
        // The menu bar and ⌘-held shortcuts on an iPad and a Mac: ⌘N is
        // New Chat here, not a second window (issue 2219).
        .commands { ConduitKeyboardCommands() }

        // A chat in a window of its own, opened from the pane beside the
        // open chat (all-live stage 2, AppState+ChatWindows.swift). The
        // first-window guard is RootView's, so it never closes these.
        WindowGroup(id: V2ChatWindow.sceneID, for: String.self) { key in
            chatWindowContent(key.wrappedValue)
        }
    }

    /// Links in a chat window go to the system, but for a Gmail
    /// conversation with its setting on. One action, kept: a new one each
    /// time would redraw every view that reads it.
    @MainActor private static let chatWindowOpenURL = OpenURLAction { url in
        GmailAppLink.openIfApplicable(url) ? .handled : .systemAction
    }

    /// A chat window's view, with what the main window's root gives every
    /// view under it: the app's state, language, theme and accent.
    private func chatWindowContent(_ key: String?) -> some View {
        V2ChatWindow(key: key)
            .environmentObject(appState)
            .environment(\.openURL, Self.chatWindowOpenURL)
            .environment(\.conduitBackgroundOwner, ConduitBackgroundOwner(dashboard: appState.activeDashboardID, profile: appState.activeProfile))
            .environment(\.locale, appLanguage.resolvedLocale)
            .preferredColorScheme(appState.themePreference.colorScheme)
            .tint(.conduitAccent)
            .environment(\.conduitAccent, accentChoice)
            .background(WindowAccentTint(choice: accentChoice))
            // A touch here is use of the app too, and says which window a
            // file opens over (WindowInUse).
            .background(InteractionIdleTouchProbe())
    }

    private var rootContent: some View {
        RootView()
            .environmentObject(appState)
            // In-app App Language: literal SwiftUI keys resolve through the
            // same selection as AppLocalization.string(…). The environment
            // locale propagates reactively (Text re-renders without identity
            // changes), and every view holding String-context copy observes
            // AppLanguageStore itself, so switching language re-renders
            // exactly those views — the root is never rebuilt, and
            // navigation/composer/sheet/window-claim state is untouched.
            .environment(\.locale, appLanguage.resolvedLocale)
            .onChange(of: appLanguage.selection) { _, _ in
                // AppState-owned display caches (slash command descriptions)
                // re-resolve outside SwiftUI state, so view re-renders alone
                // cannot refresh them.
                appState.appLanguageDidChange()
                appState.publishWidgetLanguage()
                // The Notification Service Extension writes banners in it.
                NotificationSharedSettings.appLanguage = AppLanguage.current.rawValue
                NotificationCategories.register()
            }
            .preferredColorScheme(appState.themePreference.colorScheme)
            .tint(.conduitAccent)
            // The accent colours resolve the choice from this trait, so a
            // new pick redraws in place: no view is rebuilt.
            .environment(\.conduitAccent, accentChoice)
            // Every backdrop shows the profile in use's window background
            // unless its screen names another bot (desktop#1265).
            .environment(\.conduitBackgroundOwner, ConduitBackgroundOwner(dashboard: appState.activeDashboardID, profile: appState.activeProfile))
            .background(WindowAccentTint(choice: accentChoice))
            // A cold launch's timeline notes when its first screen is up.
            .onAppear { appState.noteLaunchScreenUp() }
            // Notes touches app-wide so the backdrop can rest when idle.
            .background(InteractionIdleTouchProbe(inMainWindow: true))
            // On a Mac, a mouse wheel over a list with swipe actions
            // crashed newer macOS (#1480).
            .background(MacWheelSwipeGuardProbe())
            // The Watch app draws in the same accent. Shared once a pick
            // settles: dragging in the colour picker changes it many times.
            .task(id: accentChoice) {
                guard (try? await Task.sleep(for: .milliseconds(600))) != nil else { return }
                appState.shareWatchCallVoices()
            }
            // So does the padlock or shield: shared again once any change to
            // the notifications state settles (keys, confirmations, the
            // switch, and also unrelated ones such as push routes; the Watch
            // link sends only a context that differs from the last one).
            .task {
                let changes = PushNotificationService.shared.objectWillChange
                    .debounce(for: .milliseconds(600), scheduler: RunLoop.main)
                for await _ in changes.values {
                    appState.shareWatchCallVoices()
                }
            }
            // And when the active dashboard changes, even when nothing about
            // notifications does (a switch whose sign-in fails).
            .task(id: appState.activeDashboardID) {
                appState.shareWatchCallVoices()
            }
            // And when a bot's picture changes: the Watch's Home shows it.
            // Other combined dashboards' bots come and go with their
            // connections, and their names and pictures with their rosters.
            .task {
                let changes = Publishers.Merge3(
                    appState.$profileAvatarURLs.dropFirst().map { _ in () },
                    appState.$keptDashboardRuntimes.map { Set($0.keys) }.removeDuplicates().dropFirst().map { _ in () },
                    appState.$combinedDashboardBots.dropFirst().map { _ in () }
                )
                    .debounce(for: .milliseconds(600), scheduler: RunLoop.main)
                for await _ in changes.values {
                    appState.shareWatchCallVoices()
                }
            }
#if DEBUG
            .modifier(WidgetLaunchUITestFixture.modifier(appState: appState))
            .modifier(ScreenshotCallFixtureModifier(appState: appState))
            .modifier(VoiceMessageUITestFixtureModifier())
#endif
            // A Hermes call in the Phone app's Recents, tapped: the bot's
            // voice starts (issue 3421).
            .onContinueUserActivity("INStartCallIntent") { activity in
                HermesNativeCalls.shared.callBack(activity)
            }
            // Links Conduit writes into chats (a voice call's job link)
            // open inside the app; every other link goes to the system.
            .environment(\.openURL, OpenURLAction { url in
                if appState.routeWidgetLaunchURL(url) { return .handled }
                // A sign-in code Hermes sent in a chat asks before it signs in.
                if appState.routeConnectLink(url) { return .handled }
                // So does a Link invite, before linking.
                if appState.routeRoomLink(url) { return .handled }
                // And a computer's pairing code, before sending anything.
                if appState.routeComputerPairingLink(url) { return .handled }
                // And a computer's code to sign this phone in.
                if appState.routeComputerSignInLink(url) { return .handled }
                // And a guest invite, on Join as guest's card.
                if GuestApp.shared.openLink(url) { return .handled }
                guard let link = ConduitAppLink(url: url) else {
                    // The scheme is registered, so the system would hand a
                    // conduit link Conduit can't read straight back to it.
                    if url.scheme?.lowercased() == ConduitAppLink.scheme { return .discarded }
                    // Settings > Chat > Gmail.
                    if GmailAppLink.openIfApplicable(url) { return .handled }
                    return .systemAction
                }
                Task { @MainActor in appState.openAppLink(link) }
                return .handled
            })
            // On iPad (multiple scenes are on for CarPlay) SwiftUI opens a
            // new window for a link no open window claims, and the
            // duplicate-window guard would close it at once: the open
            // window takes every link, and every other external event
            // (Handoff) too, since Conduit has one window.
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            // Another app opening a chat: only session links, opened through
            // the same route as an in-app link once Hermes is connected, and
            // new chat links (conduit://new).
            .onOpenURL { url in
                // The Shortcuts app back from a run Hermes asked for.
                if PhoneShortcutRunner.shared.handle(url) { return }
                if appState.routeWidgetLaunchURL(url) { return }
                // A sign-in code tapped in another app (a Telegram chat with
                // Hermes): Conduit asks before it signs in.
                if appState.routeConnectLink(url) { return }
                // A Link invite someone sent, or its QR code read by the
                // Camera: Conduit asks before linking.
                if appState.routeRoomLink(url) { return }
                // A guest invite someone sent, or its QR code read by the
                // Camera: Join as guest opens on its card, with or without a dashboard.
                if GuestApp.shared.openLink(url) { return }
                // A computer's pairing code read by the Camera.
                if appState.routeComputerPairingLink(url) { return }
                // Conduit for desktop's code to sign this phone in, read by the Camera.
                if appState.routeComputerSignInLink(url) { return }
                guard let link = ConduitAppLink(externalURL: url) else { return }
                // A new chat link is the New Chat shortcut's launch, which
                // waits for the connection itself (issue 3389).
                if case .newChat = link {
                    appState.openAppLink(link)
                    return
                }
                pendingExternalLink = link
            }
            .task(id: externalLinkRouteKey) {
                guard let link = pendingExternalLink else { return }
                guard appState.isConnected else {
                    // A launch waiting for a dashboard pick signs in for it.
                    appState.releaseLaunchDashboardChoice(for: "a link")
                    return
                }
                pendingExternalLink = nil
                appState.openAppLink(link)
            }
            // A draft shared from another app while Conduit is on screen.
            .task { SharedDraftStagedObserver.start() }
            // Pictures' sizes and cards' heights from earlier launches, read
            // once off the main thread as the app opens, so the rows of a
            // chat it restores take their final height when they mount
            // (#1238). ChatView asks too; a read under way is joined.
            .task { await TranscriptPictureMemory.loadKeptSizes() }
            .task { await PushNotificationService.shared.refresh() }
            // Siri learns the cached profile names for its profile phrases,
            // and Spotlight and Siri the chats, as the app last saw them (a
            // snapshot write only refreshes them when it changed something).
            .task { ConduitChatSpotlight.refresh(from: WidgetSnapshotStore.production) }
            // A Reply a newer tap replaced, its route running or not
            // (offline, between retries): its words wait in its chat's draft.
            .onChange(of: notifications.replacedReplies, initial: true) {
                for target in notifications.takeReplacedReplies() {
                    if let reply = target.reply { appState.keepNotificationReply(reply, for: target) }
                }
            }
            // A tapped notification's chat shows as the tap comes in, before
            // the route below can run (it waits for Hermes and checks where
            // the push goes); a newer tap, or the route's end, takes it down
            // unless that chat opened.
            .onChange(of: notifications.pendingTarget, initial: true) { _, target in
                appState.releaseNotificationChatShownEarly(keeping: target)
                if let target, !notifications.pendingRouteAwaitsCall {
                    appState.showNotificationChatWhileItOpens(target)
                }
            }
            .task(id: notificationRouteKey) {
                guard let target = notifications.pendingTarget else { return }
                if notifications.pendingRouteAwaitsCall {
                    // Waiting for the call its switch would have ended (or,
                    // after a relaunch, the one Conduit closing ended): it
                    // opens once there's no call and Conduit is on screen,
                    // unless a newer tap replaced it meanwhile.
                    guard await PushNotificationService.waitForCallToEnd(
                        interval: Self.callEndRecheckInterval,
                        isReady: { appState.callWaitCanEnd }
                    ), !Task.isCancelled, notifications.pendingTarget == target else { return }
                }
                // A refusal an earlier run left on the drawer shell's error
                // line is done with: the call it waited for ended, or this
                // tap replaced the one it was about.
                appState.clearCallRefusal()
                guard appState.isConnected else {
                    // A launch waiting for a dashboard pick signs in for it.
                    appState.releaseLaunchDashboardChoice(for: "a notification")
                    notifications.notificationRouteAwaitsConnection(target)
                    return
                }
                // A new tap: a failure an earlier tap's route held is older
                // news, even for the same chat.
                if notifications.pendingRouteIsFresh {
                    appState.forgetNotificationRouteFailure()
                    appState.forgetNotificationOpenAttempt()
                } else if appState.notificationRouteWasLeft(for: target) {
                    // The user went somewhere since its last attempt (Back,
                    // another chat): its retry stands down rather than take
                    // the screen back, saying nothing (issue 3587).
                    appState.discardNotificationRouteFailure(for: target)
                    if let reply = target.reply { appState.keepNotificationReply(reply, for: target) }
                    notifications.clearPendingTarget(target)
                    return
                }
                guard notifications.beginNotificationRoute(target) else {
                    // Its window ran out while the app was offline: the
                    // attempts it did make held their last failure, and this
                    // is where the user would have been told.
                    appState.publishNotificationRouteFailure(for: target)
                    if target.call != nil {
                        HermesNativeCalls.shared.routedAnswerFailed(target)
                    }
                    if let reply = target.reply { appState.keepNotificationReply(reply, for: target) }
                    return
                }
                let outcome = await appState.openNotificationTargetOutcome(target)
                // Cancelled: a newer tap, a reconnect or a retry started
                // this route over, and that run decides what happens. An
                // identical newer tap shares this target, so clearing it
                // here would drop that run's route.
                guard !Task.isCancelled else { return }
                switch outcome {
                case .opened:
                    // A call from Hermes (#449) opens voice in its chat,
                    // unless its CallKit call ended meanwhile and let go of
                    // the route. Started before the route clears, which ends
                    // this task.
                    if let call = target.call, notifications.pendingTarget == target, !appState.answerHermesCall(call) {
                        HermesNativeCalls.shared.routedAnswerFailed(target)
                    }
                    // A Reply's words go in the chat it opened, as if typed
                    // and sent there (issue 3607).
                    if let reply = target.reply, notifications.pendingTarget == target {
                        appState.sendNotificationReply(reply, for: target)
                    }
                    notifications.clearPendingTarget(target)
                case .retry, .unverified:
                    if !notifications.handleFailedNotificationRoute(target) {
                        // The window ran out: the last failure says why, if
                        // it has something to say.
                        if case .unverified(let message) = outcome {
                            // This message is the route's last word: an
                            // earlier attempt's failure would be older news,
                            // and would sit under it on the chat's line.
                            appState.errorMessage = message
                            appState.discardNotificationRouteFailure(for: target)
                        } else {
                            // The last attempt's failure had words of its
                            // own: they were held back while a retry was due.
                            appState.publishNotificationRouteFailure(for: target)
                        }
                        if target.call != nil {
                            HermesNativeCalls.shared.routedAnswerFailed(target)
                        }
                        // A Reply whose chat never opened keeps its words in that chat's draft.
                        if let reply = target.reply {
                            appState.keepNotificationReply(reply, for: target)
                        }
                    }
                case .failed:
                    // The open already said why it can't; another try would
                    // only say it again.
                    if let reply = target.reply { appState.keepNotificationReply(reply, for: target) }
                    notifications.clearPendingTarget(target)
                    if target.call != nil {
                        HermesNativeCalls.shared.routedAnswerFailed(target)
                    }
                case .afterCall:
                    // It said it opens when the call ends; never a call's
                    // own open, which switches during its call.
                    notifications.notificationRouteAwaitsCall(target)
                case .superseded:
                    // The user went somewhere while it opened: the screen is
                    // theirs, so it isn't tried again (issue 3587).
                    appState.discardNotificationRouteFailure(for: target)
                    if let reply = target.reply { appState.keepNotificationReply(reply, for: target) }
                    notifications.clearPendingTarget(target)
                }
            }
            // A tapped invite to a room opens its join card (Linked Rooms)
            // once Hermes is connected and the plugin has said what it
            // keeps; one tapped during a call opens when the call has ended.
            .task(id: roomInviteRouteKey) {
                guard let invite = notifications.pendingRoomInvite else { return }
                var retries = 0
                while true {
                    // A refusal the call left on the drawer shell's error
                    // line is done with.
                    appState.clearCallRefusal()
                    let outcome = await appState.openRoomInvite(invite)
                    guard !Task.isCancelled, notifications.pendingRoomInvite == invite else { return }
                    switch outcome {
                    case .waiting:
                        return
                    case .afterCall:
                        guard await PushNotificationService.waitForCallToEnd(
                            interval: Self.callEndRecheckInterval,
                            isReady: { appState.callWaitCanEnd }
                        ), !Task.isCancelled, notifications.pendingRoomInvite == invite else { return }
                    case .retry:
                        // The dashboard changed while the invites were
                        // read: the one in use now decides, a few times.
                        retries += 1
                        guard retries < 3 else {
                            notifications.clearPendingRoomInvite(invite)
                            return
                        }
                    case .opened, .failed:
                        notifications.clearPendingRoomInvite(invite)
                        return
                    }
                }
            }
            // A tapped feed report opens over the screen once Hermes is
            // connected and the plugin has said what it keeps; one tapped
            // during a call opens when the call has ended.
            .task(id: feedReportRouteKey) {
                guard let report = notifications.pendingFeedReport else { return }
                var retries = 0
                while true {
                    appState.clearCallRefusal()
                    let outcome = await appState.openFeedReport(report)
                    guard !Task.isCancelled, notifications.pendingFeedReport == report else { return }
                    switch outcome {
                    case .waiting:
                        return
                    case .afterCall:
                        guard await PushNotificationService.waitForCallToEnd(
                            interval: Self.callEndRecheckInterval,
                            isReady: { appState.callWaitCanEnd }
                        ), !Task.isCancelled, notifications.pendingFeedReport == report else { return }
                    case .retry:
                        retries += 1
                        guard retries < 3 else {
                            notifications.clearPendingFeedReport(report)
                            return
                        }
                    case .opened, .failed:
                        notifications.clearPendingFeedReport(report)
                        return
                    }
                }
            }
            // Quiet for today's retry waiting for a call (or, after a
            // relaunch, the one Conduit closing ended), as a notification
            // waits above: it goes through once there's no call and Conduit
            // is on screen.
            .task(id: notifications.pulseQuietAttempt) {
                guard let target = notifications.pendingPulseQuiet else { return }
                guard await PushNotificationService.waitForCallToEnd(
                    interval: Self.callEndRecheckInterval,
                    isReady: { appState.callWaitCanEnd }
                ) else { return }
                appState.clearCallRefusal()
                // A newer tap took over meanwhile, or the day it was for ended.
                guard notifications.takePendingPulseQuiet(target) else { return }
                let quiet = await appState.quietPulseForToday(target, switching: true, wait: .seconds(20))
                if quiet || appState.pulseQuietOwnership(target) == .route {
                    appState.openPulse(card: nil)
                }
                // The quiet promised when the call ends didn't come: it
                // says so, and its tap tries again (issue 1975).
                await PulseNotifications.sayNotQuiet(quiet, target: target)
            }
            .task(id: voiceIntentRouteKey) {
                // A launch waiting for a dashboard pick signs in for Siri.
                if pendingVoiceIntents.hasPendingIntent {
                    appState.releaseLaunchDashboardChoice(for: "Siri")
                }
                // Siri's call shows its screen while it waits for Hermes.
                appState.presentWaitingCallIfNeeded()
                // A screenshot waits for Conduit to settle after connecting.
                // Settling can end on state this view doesn't observe, so
                // the route is retried on a short timer; the launch
                // deadline still bounds the wait.
                while await resolvePendingVoiceIntent() {
                    do { try await Task.sleep(for: Self.settleRecheckInterval) } catch { return }
                }
            }
            .task(id: voiceIntentDeadlineKey) {
                await waitOutPendingVoiceDeadline()
            }
            // A screenshot kept while Hermes was unreachable is attached
            // once it connects and settles.
            .task(id: parkedScreenQuestionKey) {
                appState.scheduleParkedScreenQuestionResume(recheck: Self.settleRecheckInterval)
            }
    }

    /// How often a screenshot waiting for Conduit to settle checks again.
    private static let settleRecheckInterval: Duration = .milliseconds(250)

    /// How often a notification waiting for a call checks it again; it
    /// opens once two checks in a row find no call, with Conduit on screen.
    private static let callEndRecheckInterval: Duration = .seconds(1)

    private var parkedScreenQuestionKey: String {
        "\(appState.isConnected):\(appState.isConnecting):\(appState.isProfileSwitching):\(appState.parkedScreenQuestionRevision)"
    }

    private var notificationRouteKey: String {
        "\(notifications.pendingTarget?.id ?? "none"):\(appState.isConnected):\(notifications.navigationAttempt)"
    }

    private var roomInviteRouteKey: String {
        "\(notifications.pendingRoomInvite?.id ?? "none"):\(appState.isConnected):\(appState.notifierPlugin.state != .unknown)"
    }

    private var feedReportRouteKey: String {
        "\(notifications.pendingFeedReport?.id ?? "none"):\(appState.isConnected):\(appState.notifierPlugin.state != .unknown)"
    }

    private var externalLinkRouteKey: String {
        "\(pendingExternalLink?.url.absoluteString ?? "none"):\(appState.isConnected)"
    }

    private var voiceIntentRouteKey: String {
        let connection = appState.voiceLaunchConnectionSnapshot()
        // Phase (not a bare isConnected flag) so connecting → stableFailure
        // re-evaluates the pending request while remaining disconnected.
        // Do not embed pendingSource: take() clears it without a revision
        // bump, and openVoiceConversation’s @Published mutations would flip
        // the key mid-handler and cancel the in-flight route task.
        return "\(pendingVoiceIntents.revision):\(connection.phase.rawValue)"
    }

    /// Deadline changes (new Siri enqueue / supersede) re-arm the wait; the
    /// revision already covers every other store mutation.
    private var voiceIntentDeadlineKey: String {
        guard let deadline = pendingVoiceIntents.pendingExternalLaunchDeadline else { return "none" }
        return "\(pendingVoiceIntents.revision):\(Int(deadline.timeIntervalSinceReferenceDate))"
    }

    /// Resolves the pending voice launch once. Ownership token: only the
    /// claimed request may be routed or failed; a superseded completion is
    /// discarded without publishing. Returns true when a screenshot is
    /// left waiting for Conduit to settle.
    private func resolvePendingVoiceIntent() async -> Bool {
        let router = PendingVoiceIntentRouter(store: pendingVoiceIntents)
        let connection = appState.voiceLaunchConnectionSnapshot()
        // The router takes this exact request first, before it awaits.
        let routed = pendingVoiceIntents.peekClaim()?.intent
        var screenQuestionOpened: Bool?
        let outcome = await router.routePending(connection: connection) { intent in
            // Another combined dashboard's profile: Siri's call starts there
            // in place, else Conduit switches there and goes on below.
            if await appState.handledVoiceLaunchOnFarDashboard(intent) { return true }
            if intent.source == .screenQuestion {
                let opened = await appState.openScreenQuestion(intent)
                screenQuestionOpened = opened
                return opened
            }
            return await appState.openVoiceConversation(intent)
        }
        switch outcome {
        case .failed(let message):
            // Its call screen, if one came up for it, goes.
            appState.endWaitingCall(owner: .siri)
            // A screenshot is kept when Hermes can't be reached: it is
            // attached once Hermes connects and Conduit settles.
            let request = routed?.screenQuestion
            if let request {
                appState.parkScreenQuestion(request, profile: routed?.profile)
            }
            // Past its deadline while connected but still settling, Hermes
            // was reached: the screenshot waits without the banner.
            if request == nil || !appState.isConnected {
                appState.errorMessage = message
            }
        case .superseded:
            // A newer request took over while this one found Hermes gone.
            // A call screen up for this one waits for that one instead.
            if screenQuestionOpened == false, let request = routed?.screenQuestion {
                appState.settleSupersededScreenQuestion(
                    request,
                    profile: routed?.profile,
                    newerScreenQuestionPending: pendingVoiceIntents.peekClaim()?.intent.screenQuestion != nil
                )
            }
        case .deferred:
            return routed?.screenQuestion != nil && connection.isSettling
        case .idle, .routed:
            // A call screen that came up for a launch that didn't open its
            // call (nothing pending now, or voice refused it) goes.
            appState.endWaitingCall(owner: .siri)
        }
        return false
    }

    /// Authoritative 30s backstop. Sleeps on the monotonic clock, then
    /// expires the exact claim that armed the wait — never routes through
    /// generic readiness (which could return `.waiting` again).
    private func waitOutPendingVoiceDeadline() async {
        guard let claim = pendingVoiceIntents.peekClaim(),
              let elapsedDeadline = claim.intent.externalLaunchElapsedDeadline else {
            return
        }
        let now = ContinuousClock.now
        if now < elapsedDeadline {
            do {
                try await Task.sleep(for: now.duration(to: elapsedDeadline))
            } catch {
                // Superseded/cancelled waiter must not resolve a different intent.
                return
            }
        }
        guard let expired = pendingVoiceIntents.expireClaimIfCurrent(claim) else {
            return
        }
        appState.endWaitingCall(owner: .siri)
        if expired.source == .siri {
            appState.errorMessage = PendingVoiceLaunchPolicy.expiredFailureMessage
        } else if let request = expired.screenQuestion {
            appState.parkScreenQuestion(request, profile: expired.profile)
            // Connected but still settling, Hermes was reached: the
            // screenshot is attached once Conduit settles.
            if !appState.isConnected {
                appState.errorMessage = PendingVoiceLaunchPolicy.screenQuestionFailureMessage
            }
        }
    }
}
