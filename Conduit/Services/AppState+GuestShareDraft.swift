//
//  AppState+GuestShareDraft.swift
//  Conduit
//
//  Drafts shared to a bot someone shares with this device (guest access,
//  stage 5). They wait in the same inbox as the dashboard's, are picked up
//  at the same moments and expire the same way, but open in a guest chat
//  over whatever is on screen (GuestApp.openShared), and leave the inbox once
//  sent or thrown away. One is never opened on a dashboard, whatever became
//  of the bot it was for.
//

import Foundation

extension AppState {
    /// The mark of a guest's draft being opened, apart from a dashboard's:
    /// both can be on their way at once (`noteSharedDraftOpening`).
    static let guestDraftOpeningKey = "shareDraft.guestOpening"

    /// A dashboard's sign-in (Face ID too) covers the app: guest chats wait behind it.
    var guestSharesWait: Bool { !savedDashboardRegistry.dashboards.isEmpty && showLogin }

    /// Opens the oldest draft for a shared bot. The next one waits until
    /// that chat is closed.
    func pickUpGuestDrafts(now: Date = Date(), guests: GuestApp? = nil) {
        guard isSceneActive, !isOpeningGuestDraft, !guestSharesWait, !isVoiceCallInProgress,
              let inbox = shareDraftInbox else { return }
        let guests = guests ?? GuestApp.shared
        if letGoOfDraftThatStoppedConduit(in: inbox, key: Self.guestDraftOpeningKey) {
            guests.sayShare(Self.sharedDraftStoppedConduitMessage)
        }
        guard guests.sharedChat == nil, let next = inbox.pending(now: now).first(where: {
            $0.envelope.guest != nil && !guests.sharesUnderWay.contains($0.envelope.id)
        }) else { return }
        let id = next.envelope.id
        isOpeningGuestDraft = true
        noteSharedDraftOpening(id, key: Self.guestDraftOpeningKey)
        Task { @MainActor [weak self] in
            let outcome = await guests.openShared(next, from: inbox) { [weak self] in self?.removeSharedDraft(id) }
            guard let self else { return }
            self.isOpeningGuestDraft = false
            switch outcome {
            case .opened:
                break
            case .waiting:
                self.sharedDraftOpeningEnded(id, key: Self.guestDraftOpeningKey)
            case .gone:
                self.removeSharedDraft(id)
                // Nothing opened: the next one can.
                self.pickUpGuestDrafts(guests: guests)
            }
        }
    }
}
