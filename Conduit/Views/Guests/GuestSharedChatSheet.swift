//
//  GuestSharedChatSheet.swift
//  Conduit
//
//  What another app shared to a bot someone shares with this device: a new
//  chat with that bot over whatever is on screen, so a chat already open
//  keeps its half-typed words. The guest reads it over and sends it.
//

import SwiftUI

struct GuestSharedChatSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject var appState: AppState
    @ObservedObject var model: GuestChatModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeSheetAboveAll) private var closeSheetAboveAll
    @State private var discarding = false

    var body: some View {
        if appState.guestSharesWait {
            // Locked with a picker open over this: the chat goes, its picker with it, then the
            // sheet, which would otherwise stay over the sign-in screen.
            Color.clear.task {
                while !Task.isCancelled {
                    // Again and again, so only this sheet: a ring or a bot's ask under it stays up.
                    if let closeSheetAboveAll { closeSheetAboveAll() } else { dismiss() }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
        } else {
            chat
        }
    }

    private var chat: some View {
        NavigationStack {
            GuestChatView(model: model)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(AppLocalization.string("Done")) {
                            if model.hasUnsentDraft, !model.sending { discarding = true } else { dismiss() }
                        }
                        .accessibilityIdentifier("guest.shared.done")
                    }
                }
        }
        // Done asks before anything unsent goes. The box's words aren't published, so a swipe never closes it.
        .interactiveDismissDisabled(model.chat == nil)
        .confirmationDialog(Text(verbatim: AppLocalization.string("This hasn't been sent. Discard it?", table: .rooms)),
                            isPresented: $discarding, titleVisibility: .visible) {
            Button(AppLocalization.string("Discard"), role: .destructive) { dismiss() }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        }
    }
}

/// Shows GuestApp's shared chat and its notice over the guest app or the full app. Its own
/// modifier keeps RootView's chain small enough to type-check.
struct GuestShareHost: ViewModifier {
    @ObservedObject var appState: AppState
    @ObservedObject var guestApp: GuestApp
    let isPrimaryWindow: Bool

    /// Behind a dashboard's sign-in the chat is kept, not closed: it comes back once unlocked.
    private var shows: Bool { isPrimaryWindow && !appState.guestSharesWait }

    func body(content: Content) -> some View {
        content
            .sheetAboveAll(item: Binding(get: { shows ? guestApp.sharedChat : nil },
                                         set: { if $0 == nil, shows { guestApp.closeShared() } }),
                           preferredColorScheme: appState.themePreference.colorScheme) { shared in
                GuestSharedChatSheet(appState: appState, model: shared.model)
                    .environmentObject(appState)
                    // On screen: it didn't stop Conduit.
                    .onAppear { appState.sharedDraftOpeningEnded(shared.id, key: AppState.guestDraftOpeningKey) }
            }
            .alert(item: Binding(get: { shows ? guestApp.shareNotice : nil },
                                 set: { if $0 == nil, shows { guestApp.shareNotice = nil } })) { notice in
                Alert(title: Text(verbatim: notice.title), message: Text(verbatim: notice.message),
                      dismissButton: .default(Text(AppLocalization.string("OK"))))
            }
            // However it closed (its bot taken back, its owner's revoke too), the next one can open.
            .onChange(of: guestApp.sharedChat == nil) { _, closed in
                if closed, isPrimaryWindow { appState.pickUpGuestDrafts() }
            }
            // One closed while its message was going: that's settled now, so the next one can open.
            .onChange(of: guestApp.sharesUnderWay) { _, _ in
                if isPrimaryWindow { appState.pickUpGuestDrafts() }
            }
    }
}
