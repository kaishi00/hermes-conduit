//
//  ConduitWatchApp.swift
//  Conduit Watch
//
//  Talk to Hermes from the wrist. Gemini Live runs on the Watch itself
//  (designs/apple-watch-voice-direct.md); GPT-Live runs on the Hermes host,
//  which streams it to the Watch through the push relay
//  (designs/apple-watch-gpt-live.md). The iPhone sets each call up and
//  saves it in voice history; the call itself carries on with the wrist
//  down and the phone locked.
//

import SwiftUI
import UserNotifications

@main
struct ConduitWatchApp: App {
    @StateObject private var call = WatchVoiceCall.shared
    @StateObject private var link = WatchLink.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Before launch finishes: a tapped notification can launch the app.
        UNUserNotificationCenter.current().delegate = WatchNotificationTaps.shared
        WatchLink.shared.activate()
        // Before launch finishes: a call from Hermes that launched the app
        // waits on its PushKit registry.
        HermesWatchCalls.shared.activate()
        // The Action button, a control or a shortcut (TalkToHermesIntent).
        WatchCallRequests.handler = { WatchVoiceCall.shared.requestCall(source: $0) }
        WatchVoiceCall.shared.applyScreenshotFixture()
        // One line a launch, so a support log shows the app closing and
        // opening again.
        WatchCallLog.shared.note("launched")
    }

    var body: some Scene {
        WindowGroup {
            WatchRootView()
                .environmentObject(call)
                .environmentObject(link)
                .onOpenURL { url in
                    // The watch face complications.
                    if WatchCallURL.isTalk(url) { call.requestCall(source: "complication") }
                    if WatchCallURL.isHome(url) { call.openedForHome() }
                }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            call.scenePhaseChanged(phase)
            if phase == .active { link.guests.becameActive() }
            if phase == .background { link.guests.wentToBackground() }
            // A suspended app sends nothing: the call log's waiting lines
            // go first.
            if phase == .background { WatchCallLog.shared.sendBatch() }
        }
    }
}

/// Taps on the iPhone's notifications the Watch mirrors: watchOS handles a
/// tap, and a button that opens the app, on the device where it was made.
/// A button that works in the background (Approve, Reject, Quiet for
/// today) goes to the iPhone and never comes here.
final class WatchNotificationTaps: NSObject, UNUserNotificationCenterDelegate {
    static let shared = WatchNotificationTaps()

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let identifier = response.notification.request.identifier
        let category = response.notification.request.content.categoryIdentifier
        let action = response.actionIdentifier
        let handle: @MainActor () -> Void = {
            if action != UNNotificationDismissActionIdentifier {
                WatchVoiceCall.shared.notificationTapped(identifier: identifier, category: category, action: action)
            }
            completionHandler()
        }
        // At once where it can be: the app may come to the front next.
        if Thread.isMainThread {
            MainActor.assumeIsolated(handle)
        } else {
            WatchVoiceMain.async(handle)
        }
    }

    /// One that arrives with Conduit open here shows too: a delegate
    /// without this drops it, and what it asks waits on the user.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }
}

/// The home screen, or the call while one is on screen.
struct WatchRootView: View {
    @EnvironmentObject private var call: WatchVoiceCall
    @EnvironmentObject private var link: WatchLink

    var body: some View {
        let accent = WatchAccent.color(link.phoneContext?.accent)
        Group {
            if call.isPresenting {
                WatchCallView()
                    .transition(.opacity)
            } else {
                NavigationStack {
                    WatchHomeView()
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: call.isPresenting)
        // The iPhone's accent. Not the app's tint: watchOS fills toolbar
        // buttons with it, which hid the Settings gear in a gold disc.
        .environment(\.watchAccent, accent)
        // Over any screen, a call's too: a notification tapped here is the
        // iPhone's (issue 5409).
        .alert(
            call.tappedNotification == .reply
                ? String(localized: "Your reply wasn't sent. Send it from Conduit on your iPhone.")
                : String(localized: "Open Conduit on your iPhone to see that notification."),
            isPresented: Binding(
                get: { call.tappedNotification != nil },
                set: { if !$0 { call.dismissTappedNotification() } }
            )
        ) {}
    }
}
