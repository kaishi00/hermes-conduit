//
//  GuestTapHost.swift
//  Conduit
//
//  A tapped guest notification on a device whose screen isn't the guest
//  app: the guest home over whatever is there, on the notification's chat.
//  The dashboard, and any half-typed words, stay as they were under it.
//

import SwiftUI

/// Its own modifier keeps RootView's chain small enough to type-check.
struct GuestTapHost: ViewModifier {
    @ObservedObject var appState: AppState
    @ObservedObject var guestApp: GuestApp
    let isPrimaryWindow: Bool
    /// The guest app is what the root shows.
    let rootIsHome: Bool

    /// Behind Face ID the tap is kept, not dropped: it opens once unlocked.
    private var waits: Bool { guestApp.tapScreen != nil && appState.guestTapsWait }
    private var shows: Bool { isPrimaryWindow && !waits }

    func body(content: Content) -> some View {
        content
            .sheetAboveAll(item: Binding(get: { shows ? guestApp.tapScreen : nil },
                                         set: { if $0 == nil, shows { guestApp.closeTapScreen() } }),
                           preferredColorScheme: appState.themePreference.colorScheme) { screen in
                GuestTapSheet(appState: appState, guestApp: guestApp, screen: screen)
                    .environmentObject(appState)
            }
            .onChange(of: guestApp.taps, initial: true) { _, _ in place() }
            .onChange(of: isPrimaryWindow) { _, _ in place() }
            .alert(Text(AppLocalization.string("Nobody shares their bots with you here anymore.", table: .rooms)),
                   isPresented: Binding(get: { isPrimaryWindow && guestApp.tapRefused },
                                        set: { if !$0 { guestApp.tapRefused = false } })) {
                Button(AppLocalization.string("OK"), role: .cancel) {}
            }
    }

    private func place() {
        if isPrimaryWindow { guestApp.placeTap(rootIsHome: rootIsHome) }
    }
}

private struct GuestTapSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject var guestApp: GuestApp
    let screen: GuestTapScreen
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeSheetAboveAll) private var closeSheetAboveAll

    var body: some View {
        if appState.guestTapsWait || guestApp.tapScreen != screen {
            // Locked, or a dashboard's tapped since, with something open over this (a file picker): that
            // goes first, then the sheet (GuestSharedChatSheet).
            Color.clear.task {
                while !Task.isCancelled {
                    // Again and again, so only this sheet: a ring or a bot's ask under it stays up.
                    if let closeSheetAboveAll { closeSheetAboveAll() } else { dismiss() }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
        } else {
            GuestRootView(app: guestApp, insideFullApp: true, isTapScreen: true)
        }
    }
}
