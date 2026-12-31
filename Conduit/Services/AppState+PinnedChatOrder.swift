//
//  AppState+PinnedChatOrder.swift
//  Conduit
//
//  The Pinned section in the order the person sets (issue 1354): dragged
//  in place in the V2 Chats list, or from Reorder pinned chats in a pinned
//  chat's touch-and-hold menu. The order itself is PinnedChatOrder.
//

import Foundation
import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    /// Owning dashboard and profile spelling for a row's Pinned order.
    func pinnedOrderOwner(_ session: SessionSummary) -> (dashboardID: UUID?, profile: String) {
        if let far = combinedChatDashboard(session) {
            return (far, farChatMarksRow(session, in: far).profile)
        }
        return (activeDashboardID, rowProfile(session))
    }

    /// A dashboard's Pinned chat order: the active dashboard's in-memory copy, or another combined dashboard's cached/persisted copy.
    func pinnedChatOrder(forDashboard dashboardID: UUID?) -> PinnedChatOrder {
        guard dashboardID != activeDashboardID else { return pinnedChatOrder }
        guard let dashboardID else { return pinnedChatOrder }
        return farPinnedChatOrders[dashboardID]
            ?? PinnedChatOrder(defaults: defaults, scope: Self.dashboardPreferenceBucket(dashboardID))
    }

    /// `rows` with each profile's pinned chats in its order (and across combined dashboards when other hosts' pins are present, desktop#1427).
    func arrangePinned<Row>(_ rows: [Row], session: (Row) -> SessionSummary) -> [Row] {
        let hasOther = rows.contains { combinedChatDashboard(session($0)) != nil }
        if !hasOther {
            let order = pinnedChatOrder
            guard !order.isEmpty else { return rows }
            return PinnedChatOrder.arrange(
                rows,
                profile: { rowProfile(session($0)) },
                ids: { SessionPinSync.pinIDs(for: session($0)) },
                order: { order.ids(profile: $0) },
                // All grouped by profile splits the rows per profile, each in
                // its own order: the mix is for the mixed section only.
                mixed: allProfilesGroupsByProfile ? [] : order.mixed
            )
        }
        var slotInfo: [String: (dashboardID: UUID?, profile: String)] = [:]
        func slot(for row: Row) -> String {
            let owner = pinnedOrderOwner(session(row))
            let bucket = Self.dashboardPreferenceBucket(owner.dashboardID)
            let key = PinnedChatOrder.combinedSlot(dashboard: bucket, profile: owner.profile)
            if slotInfo[key] == nil { slotInfo[key] = owner }
            return key
        }
        return PinnedChatOrder.arrange(
            rows,
            profile: slot(for:),
            ids: { SessionPinSync.pinIDs(for: session($0)) },
            order: { slotKey in
                guard let info = slotInfo[slotKey] else { return [] }
                let hostOrder = pinnedChatOrder(forDashboard: info.dashboardID)
                let exact = hostOrder.ids(profile: info.profile)
                if !exact.isEmpty { return exact }
                if let match = hostOrder.idsByProfile.keys.first(where: { Self.profilesMatch($0, info.profile) }) {
                    return hostOrder.ids(profile: match)
                }
                return []
            },
            mixed: allProfilesGroupsByProfile ? [] : combinedPinnedChatOrder
        )
    }

    func arrangePinnedNodes(_ nodes: [SessionNesting.Node]) -> [SessionNesting.Node] {
        arrangePinned(nodes, session: \.session)
    }

    /// A drag in a Pinned section: `shown` is every pinned chat that
    /// section shows, as they were shown, moved as a List's `onMove`
    /// reports it counted among them. A pinned chat that can't move (a
    /// saved row) is among them, so it keeps its place. In All's mixed
    /// Pinned section the chat also stays where it was dropped among the
    /// other profiles' and other combined dashboards' (issue 1486, desktop#1427).
    func movePinnedChats(_ shown: [SessionSummary], fromOffsets source: IndexSet, toOffset destination: Int) {
        let hasOther = shown.contains { combinedChatDashboard($0) != nil }
        if !hasOther {
            let order = pinnedChatOrder
            let shownProfiles = Set(shown.map { rowProfile($0) })
            let mixes = shownProfiles.count > 1
            if mixes {
                setPinnedChatMixedOrder(PinnedChatOrder.mixedOrder(
                    moving: shown,
                    fromOffsets: source,
                    toOffset: destination,
                    profile: { rowProfile($0) },
                    pinID: { SessionPinSync.pinID(for: $0) },
                    ids: { SessionPinSync.pinIDs(for: $0) },
                    mixed: order.mixed
                ))
            }
            // If we are in combined All with a saved combined order while other
            // combined hosts' pins are temporarily absent, keep combined order in
            // sync without disturbing absent hosts' entries.
            if isAllProfilesChatsOn, !allProfilesGroupsByProfile,
               savedDashboardRegistry.combinedGroupIDs.count >= 2,
               !combinedPinnedChatOrder.isEmpty {
                let bucket = dashboardListsScope
                setCombinedPinnedChatOrder(PinnedChatOrder.mixedOrder(
                    moving: shown,
                    fromOffsets: source,
                    toOffset: destination,
                    profile: { PinnedChatOrder.combinedSlot(dashboard: bucket, profile: rowProfile($0)) },
                    pinID: { SessionPinSync.pinID(for: $0) },
                    ids: { SessionPinSync.pinIDs(for: $0) },
                    mixed: combinedPinnedChatOrder
                ))
            }
            let orders = PinnedChatOrder.orders(
                moving: shown,
                fromOffsets: source,
                toOffset: destination,
                profile: { rowProfile($0) },
                pinID: { SessionPinSync.pinID(for: $0) },
                ids: { SessionPinSync.pinIDs(for: $0) },
                order: { order.ids(profile: $0) },
                // In the mix every profile shown keeps the order it was shown
                // in, so later activity doesn't move a chat dropped among its.
                alsoSaving: mixes ? shownProfiles : []
            )
            for (profile, ids) in orders {
                setPinnedChatOrder(ids, profile: profile)
            }
            return
        }
        var slotInfo: [String: (dashboardID: UUID?, profile: String)] = [:]
        func slot(for session: SessionSummary) -> String {
            let owner = pinnedOrderOwner(session)
            let bucket = Self.dashboardPreferenceBucket(owner.dashboardID)
            let key = PinnedChatOrder.combinedSlot(dashboard: bucket, profile: owner.profile)
            if slotInfo[key] == nil { slotInfo[key] = owner }
            return key
        }
        let shownSlots = Set(shown.map(slot(for:)))
        let mixes = !allProfilesGroupsByProfile && shownSlots.count > 1
        if mixes {
            setCombinedPinnedChatOrder(PinnedChatOrder.mixedOrder(
                moving: shown,
                fromOffsets: source,
                toOffset: destination,
                profile: slot(for:),
                pinID: { SessionPinSync.pinID(for: $0) },
                ids: { SessionPinSync.pinIDs(for: $0) },
                mixed: combinedPinnedChatOrder
            ))
        }
        let orders = PinnedChatOrder.orders(
            moving: shown,
            fromOffsets: source,
            toOffset: destination,
            profile: slot(for:),
            pinID: { SessionPinSync.pinID(for: $0) },
            ids: { SessionPinSync.pinIDs(for: $0) },
            order: { slotKey in
                guard let info = slotInfo[slotKey] else { return [] }
                return pinnedChatOrder(forDashboard: info.dashboardID).ids(profile: info.profile)
            },
            alsoSaving: mixes ? shownSlots : []
        )
        for (slotKey, ids) in orders {
            guard let info = slotInfo[slotKey] else { continue }
            if info.dashboardID == activeDashboardID {
                setPinnedChatOrder(ids, profile: info.profile)
            } else if let far = info.dashboardID {
                setFarPinnedChatOrder(ids, dashboardID: far, profile: info.profile)
            }
        }
    }

    /// The pinned chats Reorder pinned chats lists for `profile`, in the
    /// Pinned section's order: its pinned cron runs and chats, as the
    /// Chats list's All shows them.
    func pinnedChatsForOrdering(profile: String) -> [SessionSummary] {
        pinnedChatsForOrdering(target: PinnedChatsOrderTarget(profile: profile))
    }

    /// The pinned chats Reorder pinned chats lists for `target` (a single
    /// profile, a far dashboard's profile, or All's combined Pinned section).
    func pinnedChatsForOrdering(target: PinnedChatsOrderTarget) -> [SessionSummary] {
        switch target.scope {
        case .profile(let profile):
            let rows = chatListCronSessions + chatListSessions
            var seen = Set<String>()
            let pinned = rows.filter { session in
                !session.isArchived && isSessionPinned(session)
                    && combinedChatDashboard(session) == nil
                    && rowProfile(session) == profile
                    && seen.insert(SessionPinSync.pinID(for: session)).inserted
            }
            return arrangePinned(pinned, session: { $0 })
        case .farProfile(let dashboardID, let profile):
            let rows = combinedDashboardChats[dashboardID]?.sessions ?? []
            var seen = Set<String>()
            let pinned = rows.filter { session in
                !session.isArchived && isSessionPinned(session)
                    && Self.profilesMatch(session.profile ?? "default", profile)
                    && seen.insert(SessionPinSync.pinID(for: session)).inserted
            }
            return arrangePinned(pinned, session: { $0 })
        case .combined:
            let ownRows = chatListCronSessions + chatListSessions
            let included = Set(allProfilesIncluded.map { $0.lowercased() })
            var seenOwn = Set<String>()
            let ownPinned = ownRows.filter { session in
                guard !session.isArchived, isSessionPinned(session), combinedChatDashboard(session) == nil else { return false }
                let owner = rowProfile(session).lowercased()
                guard included.isEmpty || included.contains(owner) else { return false }
                return seenOwn.insert(owner + "\u{1F}" + SessionPinSync.pinID(for: session)).inserted
            }
            let listedIDs = Set(ownRows.map(\.id))
            var seenFar = Set<String>()
            let farPinned = chatListCombinedChats(excluding: listedIDs).filter { session in
                guard !session.isArchived, isSessionPinned(session), let far = combinedChatDashboard(session) else { return false }
                let key = far.uuidString + "\u{1F}" + (session.profile ?? "default").lowercased() + "\u{1F}" + SessionPinSync.pinID(for: session)
                return seenFar.insert(key).inserted
            }
            let merged = V2FilterSelection.mergedByRecency(ownPinned, farPinned)
            return arrangePinned(merged, session: { $0 })
        }
    }

    /// The profile in use's Pinned order, for Sync across devices. Each
    /// profile's ledger is its own, as Hermes keeps its pins per profile.
    var pinnedChatOrderSlot: SyncedPreferenceSlot {
        SyncedPreferenceSlot(
            key: "chats.pinned_order",
            read: { [weak self] in
                guard let self else { return nil }
                let ids = self.pinnedChatOrder.ids(profile: self.activeProfile)
                return ids.isEmpty ? nil : ids
            },
            write: { [weak self] value in
                guard let self else { return }
                self.setPinnedChatOrder(value as? [String] ?? [], profile: self.activeProfile)
            },
            merge: .appendHostNames
        )
    }
}

extension AppState {
    // MARK: - Pinning chats, and the saved order of chats, bots and rooms

    /// A far row's pin write still in flight: a per-toggle token orders
    /// concurrent toggles (cleanup never reuses one), `pending` overrides
    /// stale far listings until settled, and `accepted` is the last
    /// host-confirmed value to revert to on failure.
    struct FarPinWriteChange: Equatable {
        var token: UUID
        var pending: Bool
        var accepted: Bool
    }

    /// A far profile's saved order its host hasn't acknowledged yet: a
    /// generation orders rapid reorders and the lifecycle names the dashboard
    /// lifetime it was queued in, so only the latest upload's answer in that
    /// same lifetime clears the pending marker (desktop#1427 review).
    struct FarPinnedOrderUpload: Equatable {
        var generation: UInt64
        var lifecycle: UInt64
        var ids: [String]
    }

    private func farPinWriteKey(pinID: String, profile: String, in far: UUID) -> String {
        "\(far.uuidString)\u{1F}\(profile.lowercased())\u{1F}\(pinID)"
    }

    private func farOrderSyncKey(dashboardID: UUID, profile: String) -> String {
        "\(dashboardID.uuidString)|\(profile.lowercased())"
    }

    func isSessionPinned(_ session: SessionSummary) -> Bool {
        // Another combined dashboard's row keeps its own host's pinned flag
        // (with pending-write protection while a toggle is in flight) so
        // combined dashboards show one Pinned section across hosts (desktop#1427).
        if let far = combinedChatDashboard(session) {
            let (row, profile) = farChatMarksRow(session, in: far)
            for id in SessionPinSync.pinIDs(for: row) {
                if let change = farPinWriteChanges[farPinWriteKey(pinID: id, profile: profile, in: far)] {
                    return change.pending
                }
            }
            return session.isPinned == true
        }
        let ids = SessionPinSync.pinIDs(for: session)
        let owner = rowProfile(session)
        if owner != activeProfile {
            // Another profile's row in All: Hermes' flag when its listing
            // has one, else the pins this phone keeps for that profile.
            // A phone-only value stands on the phone, over the listing, in
            // both directions: a refused pin stays, and a refused unpin
            // isn't repainted by the host's unchanged flag (issue 4186). The
            // mark keeps its value, so it stands after a dashboard switch
            // emptied the local list too (issue 4192).
            if let phoneOnly = sessionPinSync.phoneOnlyValue(pinID: pinID(for: session), profile: owner) { return phoneOnly }
            let kept = (pinnedSessionIDsByProfile[owner] ?? []).contains { ids.contains($0) }
            return session.isPinned ?? kept
        }
        if isPinnedWithoutTheSavedList(session) { return true }
        guard let saved = savedChatListForActiveScope else { return false }
        // A kept row is listed only because it is pinned.
        if saved.isKeptRow(session) { return true }
        // A dashboard switch starts the phone's pins over until Hermes'
        // arrive with its list; the saved list keeps its own meanwhile.
        guard pinnedSessionIDs.isEmpty, saved.isShowingSavedRows else { return false }
        return saved.showedAsPinned(session)
    }

    /// Whether the phone's own pins or Hermes' flag pin a row of the
    /// profile in use, with no word from the saved Chats list: what that
    /// list is saved by, so a pin it alone remembers isn't saved into it
    /// again (issue 5286).
    func isPinnedWithoutTheSavedList(_ session: SessionSummary) -> Bool {
        if isInThePhonesPins(session) { return true }
        // Hermes' flag on this row can stand in for a pin a read left out of
        // the phone's list (a read that never reconciled, or a row another
        // dashboard handed us). It cannot repaint a value one of our writes
        // is still waiting to land (issue 4081).
        guard session.isPinned == true, let host = dashboardTicketBridge?.baseURL else { return false }
        return sessionPinSync.canTrustHostPinnedFlag(for: session, profile: rowProfile(session), host: host)
    }

    /// Whether the phone's own list of pins names the row, under any of its
    /// ids. The one word a row kept from the saved list is saved again on:
    /// its flag was read with that list, not with the live one.
    func isInThePhonesPins(_ session: SessionSummary) -> Bool {
        let ids = SessionPinSync.pinIDs(for: session)
        return pinnedSessionIDs.contains { ids.contains($0) }
    }

    func toggleSessionPinned(_ session: SessionSummary) {
        if let far = combinedChatDashboard(session) {
            toggleFarSessionPinned(session, in: far)
            return
        }
        let profile = rowProfile(session)
        guard sessionBelongsToProfile(session, profile: profile) else { return }
        let pinned = !isSessionPinned(session)
        setLocalPin(session, pinned: pinned, profile: profile)
        if profile != activeProfile {
            updateAllProfilesCatalogRow(session) { $0.isPinned = pinned }
        }
        let pinID = pinID(for: session)
        // A row's own `pinned` flag is proof this host reports the flag for
        // the profile, even before its own list was read: a row visited
        // first in All must still send its write (issue 4186). A saved row
        // acts on a list Hermes hasn't sent yet, so it waits for the live
        // one, and the live bridge seeds the sync host when All gets there
        // first (issue 4189). A kept pinned row (the newest page is in, its
        // older pages still loading) is this dashboard's own chat on the
        // live bridge, so it writes too, or the full listing would put an
        // unpin back (issue 4194).
        guard let bridge = dashboardTicketBridge, !waitsForLiveChatList(session) else { return }
        if sessionPinSync.host != bridge.baseURL {
            sessionPinSync.setHost(bridge.baseURL)
        }
        guard sessionPinSync.supportsPins(profile: profile, host: bridge.baseURL)
                || session.isPinned != nil else { return }
        if sessionPinSync.isPhoneOnly(pinID: pinID, profile: profile) {
            // Hermes didn't take this chat's pin before: an unpin stays on
            // the phone, the mark keeping it (and listings off it). A pin
            // asks Hermes again; another failure marks it again.
            guard pinned else {
                sessionPinSync.notePhoneOnlyValue(pinID: pinID, profile: profile, pinned: false)
                persistHostPinSyncState()
                return
            }
            sessionPinSync.clearPhoneOnly(pinID: pinID, profile: profile)
            persistHostPinSyncState()
        }
        let generation = recordHostPinWrite(pinID: pinID, profile: profile, pinned: pinned)
        // The snapshot goes out with the pending write in place, so a row
        // still carrying the old host flag can't put an unpin back in it
        // (issue 4081).
        publishWidgetSnapshot()
        enqueueHostPinWrite { [weak self] in
            guard let self, self.sessionPinSync.host == bridge.baseURL else { return }
            do {
                try await self.sendHostPin(session.id, pinned: pinned, profile: profile, using: bridge)
            } catch DashboardTicketBridgeError.http(status: let status, detail: _) where status == 404 || status == 410 {
                // The chat is gone from the host; its pin and ledger key go
                // with it, as a refused upload's do (issue 4133).
                guard self.sessionPinSync.host == bridge.baseURL else { return }
                if pinned {
                    self.dropGoneChatPin(pinID: pinID, profile: profile, generation: generation)
                } else {
                    self.dropGoneChatUnpin(pinID: pinID, profile: profile, generation: generation)
                }
            } catch {
                // Hermes refused the chat (old local history only the
                // computer running it may change) or the write failed. The
                // pin stays as the person set it, on the phone only, rather
                // than flip back; the notice says why. Pinning it again asks
                // Hermes again.
                sessionCatalogLog.notice("Pin kept on phone: \(LogRedaction.describing(error), privacy: .public)")
                guard self.sessionPinSync.host == bridge.baseURL,
                      self.keepPinOnPhone(pinID, profile: profile, generation: generation, pinned: pinned) else { return }
                self.showPinSyncNotice(for: error, pinned: pinned)
            }
        }
    }

    func setLocalPin(_ session: SessionSummary, pinned: Bool, profile: String) {
        let pinID = pinID(for: session)
        var pins = pinnedSessionIDsByProfile[profile] ?? []
        if pinned {
            pins.removeAll { $0 == pinID }
            pins.append(pinID)
        } else {
            let ids = SessionPinSync.pinIDs(for: session)
            pins.removeAll { ids.contains($0) }
            // A host-only pin isn't in the ledger, so `storePins` has
            // nothing to drop. Lose its saved place anyway, or pinning it
            // again would keep the old rank (issue 4081).
            dropFromPinnedChatOrder(ids, profile: profile)
        }
        storePins(pins, profile: profile)
        publishWidgetSnapshot()
    }

    /// Saves a profile's Pinned order (issue 1354): the chats' pin ids,
    /// top first.
    func setPinnedChatOrder(_ ids: [String], profile: String) {
        var order = pinnedChatOrder
        order.set(ids, profile: profile)
        guard order != pinnedChatOrder else { return }
        pinnedChatOrder = order
        order.save(to: defaults, scope: dashboardListsScope)
    }

    /// Saves the bots' order (BotOrder), set here or from Sync across
    /// devices.
    func setBotOrder(_ order: BotOrder) {
        guard order != botOrder else { return }
        botOrder = order
        order.save(to: defaults, key: BotOrder.storageKey(scope: dashboardListsScope))
        publishWidgetSnapshot()
    }

    /// Saves the group chats' order, set on Bots Home or from Sync across
    /// devices.
    func setGroupRoomOrder(_ order: BotOrder) {
        let order = order.kind == .rooms ? order : BotOrder(names: order.names, kind: .rooms)
        guard order != groupRoomOrder else { return }
        groupRoomOrder = order
        order.save(to: defaults, key: BotOrder.roomStorageKey(scope: dashboardListsScope))
    }

    /// Saves where All's mixed Pinned section holds each profile's chats
    /// (issue 1486), on this device only.
    func setPinnedChatMixedOrder(_ keys: [String]) {
        var order = pinnedChatOrder
        order.setMixed(keys)
        guard order != pinnedChatOrder else { return }
        pinnedChatOrder = order
        order.save(to: defaults, scope: dashboardListsScope)
    }

    /// Pins or unpins another combined dashboard's chat on its owning host
    /// through its kept bridge (desktop#1427): guards on a live bridge first,
    /// holds pending-write intent against concurrent reads, and reverts with
    /// a far-specific notice if that host refuses or drops the write.
    func toggleFarSessionPinned(_ session: SessionSummary, in far: UUID) {
        guard let bridge = keptDashboardRuntimes[far]?.bridge else {
            showSessionMutationNotice(AppLocalization.string("Reconnect to Hermes to change this conversation."))
            return
        }
        let (row, profile) = farChatMarksRow(session, in: far)
        let currentPinned = isSessionPinned(session)
        let pinned = !currentPinned
        let key = farPinWriteKey(pinID: SessionPinSync.pinID(for: row), profile: profile, in: far)
        let token = UUID()
        var change = farPinWriteChanges[key] ?? FarPinWriteChange(token: token, pending: currentPinned, accepted: currentPinned)
        change.token = token
        change.pending = pinned
        farPinWriteChanges[key] = change
        keepFarRowPinned(row, profile: profile, in: far, pinned: pinned)
        publishCombinedWidgetWorkspaces()
        enqueueHostPinWrite { [weak self] in
            guard let self else { return }
            do {
                try await self.sendHostPin(row.id, pinned: pinned, profile: profile, using: bridge)
                self.farPinWriteChanges[key]?.accepted = pinned
                // A newer toggle takes a fresh token, so this completion only
                // settles its own write. A successful unpin always leaves the
                // order: a stale list read that still says pinned isn't a
                // re-pin (desktop#1427 review).
                guard self.farPinWriteChanges[key]?.token == token else { return }
                self.farPinWriteChanges[key] = nil
                self.keepFarRowPinned(row, profile: profile, in: far, pinned: pinned)
                if !pinned {
                    self.dropFromFarPinnedChatOrder(SessionPinSync.pinIDs(for: row), dashboardID: far, profile: profile)
                }
                self.publishCombinedWidgetWorkspaces()
            } catch DashboardTicketBridgeError.http(status: let status, detail: _) where status == 404 || status == 410 {
                // Chat is gone on its host: drop its pin state and order quietly (issue 4133).
                guard self.farPinWriteChanges[key]?.token == token else { return }
                self.farPinWriteChanges[key] = nil
                self.keepFarRowPinned(row, profile: profile, in: far, pinned: false)
                self.dropFromFarPinnedChatOrder(SessionPinSync.pinIDs(for: row), dashboardID: far, profile: profile)
                self.publishCombinedWidgetWorkspaces()
            } catch {
                sessionCatalogLog.notice("Far pin write failed: \(LogRedaction.describing(error), privacy: .public)")
                guard self.farPinWriteChanges[key]?.token == token else { return }
                let accepted = self.farPinWriteChanges[key]?.accepted ?? !pinned
                self.farPinWriteChanges[key] = nil
                self.keepFarRowPinned(row, profile: profile, in: far, pinned: accepted)
                // The host left it unpinned (a re-pin that failed after an
                // accepted unpin): give up the saved rank too, so a later pin
                // puts it on top (desktop#1427 review).
                if !accepted {
                    self.dropFromFarPinnedChatOrder(SessionPinSync.pinIDs(for: row), dashboardID: far, profile: profile)
                }
                self.publishCombinedWidgetWorkspaces()
                self.showFarPinFailureNotice(for: error, pinned: pinned, dashboardID: far)
            }
        }
    }

    func showFarPinFailureNotice(for error: Error, pinned: Bool, dashboardID: UUID) {
        let reason = UserFacingError.message(for: error)
        let action = pinned ? AppLocalization.string("Pin") : AppLocalization.string("Unpin")
        let target: String
        if let label = savedDashboardRegistry.dashboard(with: dashboardID)?.label.trimmingCharacters(in: .whitespacesAndNewlines),
           !label.isEmpty {
            target = "\(action) (\(label))"
        } else {
            target = action
        }
        publishNotice(PinSyncNotice(
            message: AppLocalization.string("Could not save \(target): \(reason)"),
            systemImage: "pin.fill"
        ))
    }

    /// Saves the cross-dashboard combined Pinned order (desktop#1427), on this device only.
    func setCombinedPinnedChatOrder(_ keys: [String]) {
        let cleaned = PinnedChatOrder.uniqueKeys(keys)
        guard cleaned != combinedPinnedChatOrder else { return }
        combinedPinnedChatOrder = cleaned
        PinnedChatOrder.saveCombined(cleaned, to: defaults)
    }

    /// Drops entries whose dashboard left the combined group, or forgets the
    /// combined Pinned order once the group falls below two dashboards.
    func pruneCombinedPinnedChatOrder() {
        let group = savedDashboardRegistry.combinedGroupIDs
        let kept: [String]
        if group.count < 2 {
            kept = []
        } else {
            let buckets = Set(group.map { Self.dashboardPreferenceBucket($0) })
            kept = combinedPinnedChatOrder.filter { key in
                guard let sep = key.firstIndex(of: "\u{1F}") else { return false }
                return buckets.contains(String(key[..<sep]))
            }
        }
        guard kept != combinedPinnedChatOrder else { return }
        combinedPinnedChatOrder = kept
        PinnedChatOrder.saveCombined(kept, to: defaults)
    }

    /// Saves another combined dashboard's per-profile Pinned order locally and
    /// syncs `chats.pinned_order` to that host when Sync across devices is on.
    func setFarPinnedChatOrder(_ ids: [String], dashboardID: UUID, profile: String, syncToHost: Bool = true) {
        let scope = Self.dashboardPreferenceBucket(dashboardID)
        var order = pinnedChatOrder(forDashboard: dashboardID)
        let before = order.ids(profile: profile)
        order.set(ids, profile: profile)
        let changed = order.ids(profile: profile) != before
        if syncToHost {
            let syncKey = farOrderSyncKey(dashboardID: dashboardID, profile: profile)
            farPinnedOrderRevisions[syncKey, default: 0] &+= 1
        }
        if farPinnedChatOrders[dashboardID] != order {
            farPinnedChatOrders[dashboardID] = order
            order.save(to: defaults, scope: scope)
        }
        if syncToHost, changed {
            sendFarPinnedChatOrder(order.ids(profile: profile), dashboardID: dashboardID, profile: profile)
        }
    }

    /// Removes an unpinned chat from a far dashboard's per-profile order and
    /// the combined order, syncing the profile order back to that host.
    func dropFromFarPinnedChatOrder(_ ids: Set<String>, dashboardID: UUID, profile: String) {
        let scope = Self.dashboardPreferenceBucket(dashboardID)
        var order = pinnedChatOrder(forDashboard: dashboardID)
        let before = order.ids(profile: profile)
        order.drop(ids, profile: profile)
        let syncKey = farOrderSyncKey(dashboardID: dashboardID, profile: profile)
        farPinnedOrderRevisions[syncKey, default: 0] &+= 1
        if farPinnedChatOrders[dashboardID] != order {
            farPinnedChatOrders[dashboardID] = order
            order.save(to: defaults, scope: scope)
            if order.ids(profile: profile) != before {
                sendFarPinnedChatOrder(order.ids(profile: profile), dashboardID: dashboardID, profile: profile)
            }
        }
        let combinedDrop = Set(ids.map { PinnedChatOrder.combinedKey(dashboard: scope, profile: profile, id: $0) })
        if combinedPinnedChatOrder.contains(where: { combinedDrop.contains($0) }) {
            setCombinedPinnedChatOrder(combinedPinnedChatOrder.filter { !combinedDrop.contains($0) })
        }
    }

    /// Pushes `chats.pinned_order` for one profile to another combined
    /// dashboard's plugin, remembering it until that host acknowledges it so a
    /// failed upload is retried on the next dashboard refresh (desktop#1427).
    func sendFarPinnedChatOrder(_ ids: [String], dashboardID: UUID, profile: String) {
        guard syncedPreferences.isEnabled else { return }
        _ = enqueueFarPinnedChatOrderUpload(ids, dashboardID: dashboardID, profile: profile)
    }

    /// Queues one profile's upload behind any still on their way to the same
    /// host, so rapid reorders always reach it oldest first and the host can't
    /// keep an older order after a newer one. It is bound to the bridge and
    /// dashboard lifecycle kept now, so an upload queued before a drop can
    /// never send its stale order through a replacement connection
    /// (desktop#1427 review).
    private func enqueueFarPinnedChatOrderUpload(
        _ ids: [String],
        dashboardID: UUID,
        profile: String
    ) -> Task<Bool, Never> {
        let syncKey = farOrderSyncKey(dashboardID: dashboardID, profile: profile)
        let previous = farPinnedOrderUploadTail[syncKey]
        let lifecycle = farPinnedOrderLifecycle[dashboardID, default: 0]
        let generation = (farPinnedOrderUploads[syncKey]?.generation ?? 0) &+ 1
        farPinnedOrderUploads[syncKey] = FarPinnedOrderUpload(generation: generation, lifecycle: lifecycle, ids: ids)
        let bridge = keptDashboardRuntimes[dashboardID]?.bridge
        let task = Task { @MainActor [weak self, previous] in
            _ = await previous?.value
            guard let self,
                  self.farPinnedOrderLifecycle[dashboardID, default: 0] == lifecycle,
                  let bridge,
                  self.keptDashboardRuntimes[dashboardID]?.bridge === bridge else { return false }
            return await self.uploadFarPinnedChatOrder(
                ids,
                generation: generation,
                lifecycle: lifecycle,
                dashboardID: dashboardID,
                profile: profile,
                bridge: bridge
            )
        }
        farPinnedOrderUploadTail[syncKey] = task
        return task
    }

    /// The profiles of `dashboardID`, among those it lists, whose saved order
    /// its host hasn't acknowledged yet, so a refresh includes them even after
    /// their last pinned chat was unpinned (desktop#1427 review).
    func farPinnedOrderUploadProfiles(dashboardID: UUID, among profiles: [String]) -> [String] {
        profiles.filter { farPinnedOrderUploads[farOrderSyncKey(dashboardID: dashboardID, profile: $0)] != nil }
    }

    /// Sends one profile's saved order and clears its pending marker only when
    /// this generation is still the latest queued one. Returns whether the
    /// host accepted it.
    @discardableResult
    func uploadFarPinnedChatOrder(
        _ ids: [String],
        generation: UInt64,
        lifecycle: UInt64,
        dashboardID: UUID,
        profile: String,
        bridge: DashboardTicketBridge
    ) async -> Bool {
        guard syncedPreferences.isEnabled else { return false }
        let syncKey = farOrderSyncKey(dashboardID: dashboardID, profile: profile)
        let path = DashboardPath.withProfile(SyncedPreferencesEngine.path, profile: profile)
        let pinnedValue: Any = ids.isEmpty ? NSNull() : ids
        let body: [String: Any] = [
            "installation_id": agentSettings.installationID,
            "device": SyncedPreferencesController.deviceName,
            "changes": ["chats.pinned_order": pinnedValue],
        ]
        do {
            _ = try await bridge.requestJSON(path: path, method: "PUT", body: body)
            if farPinnedOrderUploads[syncKey]?.generation == generation,
               farPinnedOrderUploads[syncKey]?.lifecycle == lifecycle {
                farPinnedOrderUploads[syncKey] = nil
            }
            return true
        } catch {
            return false
        }
    }

    /// Reads each pinned profile's synced `chats.pinned_order` from another
    /// combined dashboard once per kept connection (retrying transient failures
    /// and respecting newer local reorders). A failed upload goes first, so the
    /// host's older copy never overwrites the newer local order.
    func readFarPinnedChatOrders(dashboardID: UUID, bridge: DashboardTicketBridge, profiles: [String]) async {
        guard syncedPreferences.isEnabled, !profiles.isEmpty,
              keptDashboardRuntimes[dashboardID]?.bridge === bridge,
              keptDashboardRuntimes[dashboardID]?.runtime.notifierPlugin.reports(SyncedPreferencesEngine.capability) == true else { return }
        let bridgeID = ObjectIdentifier(bridge)
        for profile in profiles {
            let readKey = farOrderSyncKey(dashboardID: dashboardID, profile: profile)
            guard !farPinnedOrderReadInFlight.contains(readKey) else { continue }
            // A pending upload goes before the read marker is consulted: a
            // profile already read on this bridge still owes its host a newer
            // order, and skipping it would leave that order unsent.
            if let pending = farPinnedOrderUploads[readKey] {
                farPinnedOrderReadInFlight.insert(readKey)
                let uploaded = await enqueueFarPinnedChatOrderUpload(
                    pending.ids,
                    dashboardID: dashboardID,
                    profile: profile
                ).value
                farPinnedOrderReadInFlight.remove(readKey)
                if uploaded, farPinnedOrderUploads[readKey] == nil {
                    farPinnedOrderReadBridges[readKey] = bridgeID
                }
                continue
            }
            guard farPinnedOrderReadBridges[readKey] != bridgeID else { continue }
            farPinnedOrderReadInFlight.insert(readKey)
            let revisionBefore = farPinnedOrderRevisions[readKey] ?? 0
            let path = DashboardPath.withProfile(SyncedPreferencesEngine.path, profile: profile)
            let response = try? await readKeptDashboardJSON(bridge, path: path)
            farPinnedOrderReadInFlight.remove(readKey)
            guard let response,
                  keptDashboardRuntimes[dashboardID]?.bridge === bridge,
                  isInCombinedGroup(dashboardID),
                  let rawEntries = response["values"] as? [String: Any] else { continue }
            // A response a newer local reorder discarded stays eligible for a
            // later read; only an applied one counts as read.
            guard (farPinnedOrderRevisions[readKey] ?? 0) == revisionBefore else { continue }
            farPinnedOrderReadBridges[readKey] = bridgeID
            guard let entry = rawEntries["chats.pinned_order"] as? [String: Any],
                  let value = entry["value"] else { continue }
            let ids: [String]
            if value is NSNull {
                ids = []
            } else if let raw = value as? [String] {
                ids = raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            } else {
                continue
            }
            setFarPinnedChatOrder(ids, dashboardID: dashboardID, profile: profile, syncToHost: false)
        }
    }

    /// An unpinned chat leaves the order, so pinning it again puts it on top.
    func dropFromPinnedChatOrder(_ ids: Set<String>, profile: String) {
        var order = pinnedChatOrder
        order.drop(ids, profile: profile)
        if order != pinnedChatOrder {
            pinnedChatOrder = order
            order.save(to: defaults, scope: dashboardListsScope)
        }
        let combinedDrop = Set(ids.map { PinnedChatOrder.combinedKey(dashboard: dashboardListsScope, profile: profile, id: $0) })
        if combinedPinnedChatOrder.contains(where: { combinedDrop.contains($0) }) {
            setCombinedPinnedChatOrder(combinedPinnedChatOrder.filter { !combinedDrop.contains($0) })
        }
    }
}

extension AppState {
    // MARK: - Lists kept per dashboard

    /// The bucket the active dashboard's stars, Pinned order and Bots
    /// Home's orders are kept under. They name that host's chats, bots and
    /// rooms, which another host doesn't have (or has under the same
    /// strings for other things), so each dashboard keeps its own and a
    /// switch reads the selected one's. Before, one phone-wide copy was
    /// wiped at every switch, and Sync across devices then took the empty
    /// copy to the host, which reshuffled Bots Home.
    var dashboardListsScope: String { Self.dashboardPreferenceBucket(activeDashboardID) }

    /// The selected dashboard's stars, saved orders and read ledger: at
    /// launch and on every switch.
    func loadDashboardLists(dashboardID: UUID?) {
        let scope = Self.dashboardPreferenceBucket(dashboardID)
        // The others' are read anew: the one that was on screen changed its
        // own meanwhile.
        farSessionStarsByDashboard = [:]
        if let dashboardID { farPinnedChatOrders[dashboardID] = nil }
        sessionStars = SessionStars(defaults: defaults, scope: scope)
        pinnedChatOrder = PinnedChatOrder(defaults: defaults, scope: scope)
        botOrder = BotOrder(defaults: defaults, key: BotOrder.storageKey(scope: scope))
        groupRoomOrder = BotOrder(defaults: defaults, key: BotOrder.roomStorageKey(scope: scope), kind: .rooms)
        botCategoryOrder = BotOrder(defaults: defaults, key: BotCategories.storageKey(scope: scope))
        groupRoomCategories = BotCategories.roomCategories(defaults.dictionary(forKey: BotCategories.roomStorageKey(scope: scope)))
        chatCategories = ChatCategories(defaults: defaults, scope: scope)
        // The others' are read anew from what's saved: the one that was on
        // screen changed its own meanwhile. The one now on screen keeps its
        // unsent mark until its own sync sends that copy (issue 3899).
        farChatCategoryCache = [:]
        projectOrder = ProjectOrder(defaults: defaults, scope: scope)
        loadChatReadState(dashboardID: dashboardID)
    }

    /// Drops a dashboard's stars, saved orders and hidden projects (Sign
    /// Out, Remove, or a connection to a server outside the saved
    /// dashboards), and empties the ones in use when it's the selected one.
    /// Its sync ledgers forget them too, so the next sign-in takes the
    /// host's copy rather than sending the empty one there.
    func forgetDashboardLists(dashboardID: UUID?) {
        let scope = Self.dashboardPreferenceBucket(dashboardID)
        forgetChatCategoriesBases(for: dashboardID)
        if let dashboardID {
            syncedPreferences.forgetLedgerValues(keys: Self.dashboardScopedSyncKeys, onlyDashboard: dashboardID.uuidString)
        }
        StudioRoomChoicesStore.shared.forget(dashboard: scope)
        for key in [
            SessionStars.storageKey(scope: scope),
            SessionStars.tombstoneStorageKey(scope: scope),
            PinnedChatOrder.storageKey(scope: scope),
            PinnedChatOrder.mixedStorageKey(scope: scope),
            BotOrder.storageKey(scope: scope),
            BotOrder.roomStorageKey(scope: scope),
            BotCategories.storageKey(scope: scope),
            BotCategories.roomStorageKey(scope: scope),
            ChatCategories.storageKey(scope: scope),
            ProjectOrder.storageKey(scope: scope),
            Self.chatReadLedgerKey(scope: scope),
            Self.owedSyncedKeysStorageKey(dashboardID),
        ] {
            defaults.removeObject(forKey: key)
        }
        if let dashboardID {
            forgetPulseFoldedBriefs(of: dashboardID)
        } else {
            defaults.removeObject(forKey: Self.pulseFoldedBriefsKey)
            pulseFoldedBriefs = [:]
        }
        // Global lists shared across dashboards stay intact while another saved
        // dashboard remains; clear them only on unscoped sign-out or when no
        // other saved dashboard exists.
        let clearsGlobalLists = dashboardID == nil
            || savedDashboardRegistry.dashboards.allSatisfy { $0.id == dashboardID }
        if clearsGlobalLists {
            defaults.removeObject(forKey: "conduit.v2.pinnedCronJobs")
            forgetDismissedRoomEntries()
        }
        for key in [HiddenChatProjects.key, HiddenChatSources.key] {
            guard var hidden = defaults.dictionary(forKey: key) as? [String: [String]] else { continue }
            let prefix = HiddenChatProjects.owner(dashboard: scope, profile: "")
            let before = hidden.count
            hidden = hidden.filter { !$0.key.hasPrefix(prefix) }
            if hidden.count != before { defaults.set(hidden, forKey: key) }
        }
        if let dashboardID {
            farSessionStarsByDashboard[dashboardID] = nil
            farChatCategoryCache[dashboardID] = nil
            farChatCategoriesReadBridges[dashboardID] = nil
            markFarChatCategoriesUnsent(dashboardID, false)
            farChatCategoriesUploadTail[dashboardID] = nil
            farPinnedChatOrders[dashboardID] = nil
            // Anything queued for it before now is from an older lifecycle and
            // must not send through a later connection (desktop#1427 review).
            farPinnedOrderLifecycle[dashboardID, default: 0] &+= 1
            let prefix = "\(dashboardID.uuidString)|"
            farPinnedOrderReadBridges = farPinnedOrderReadBridges.filter { !$0.key.hasPrefix(prefix) }
            farPinnedOrderReadInFlight = farPinnedOrderReadInFlight.filter { !$0.hasPrefix(prefix) }
            farPinnedOrderRevisions = farPinnedOrderRevisions.filter { !$0.key.hasPrefix(prefix) }
            farPinnedOrderUploads = farPinnedOrderUploads.filter { !$0.key.hasPrefix(prefix) }
            farPinnedOrderUploadTail = farPinnedOrderUploadTail.filter { !$0.key.hasPrefix(prefix) }
            let pinPrefix = "\(dashboardID.uuidString)\u{1F}"
            farPinWriteChanges = farPinWriteChanges.filter { !$0.key.hasPrefix(pinPrefix) }
            let bucketPrefix = scope + "\u{1F}"
            if combinedPinnedChatOrder.contains(where: { $0.hasPrefix(bucketPrefix) }) {
                setCombinedPinnedChatOrder(combinedPinnedChatOrder.filter { !$0.hasPrefix(bucketPrefix) })
            }
        }
        guard scope == dashboardListsScope else { return }
        loadDashboardLists(dashboardID: dashboardID)
    }

    /// One-time move of the phone-wide stars, orders and hidden projects
    /// into the dashboard selected at launch, the one they were last kept
    /// for. Every other dashboard starts empty, and Sync across devices
    /// brings it its host's copy: its ledger forgets these keys, so the
    /// empty copy isn't taken for a change and sent. A dashboard switch on
    /// an older build may already have wiped the phone-wide copy, so the
    /// ledgers are reset once even when there's nothing to move, the
    /// selected dashboard's too then.
    func adoptLegacyDashboardLists(into dashboardID: UUID?) {
        guard let dashboardID, !defaults.bool(forKey: Self.dashboardListsAdoptedKey) else { return }
        let scope = Self.dashboardPreferenceBucket(dashboardID)
        var moved = false
        for (legacy, scoped) in [
            (SessionStars.storageKey, SessionStars.storageKey(scope: scope)),
            (PinnedChatOrder.storageKey, PinnedChatOrder.storageKey(scope: scope)),
            (PinnedChatOrder.mixedStorageKey, PinnedChatOrder.mixedStorageKey(scope: scope)),
            (BotOrder.storageKey, BotOrder.storageKey(scope: scope)),
            (BotOrder.roomStorageKey, BotOrder.roomStorageKey(scope: scope)),
        ] {
            guard let value = defaults.object(forKey: legacy) else { continue }
            if defaults.object(forKey: scoped) == nil { defaults.set(value, forKey: scoped) }
            defaults.removeObject(forKey: legacy)
            moved = true
        }
        if let adopted = HiddenChatProjects.adoptingUnscoped(defaults.object(forKey: HiddenChatProjects.key), into: scope) {
            defaults.set(adopted, forKey: HiddenChatProjects.key)
            moved = true
        }
        syncedPreferences.forgetLedgerValues(
            keys: Self.dashboardScopedSyncKeys,
            exceptDashboard: moved ? dashboardID.uuidString : nil
        )
        defaults.set(true, forKey: Self.dashboardListsAdoptedKey)
    }

    /// Set once the phone-wide lists have moved to a dashboard.
    static let dashboardListsAdoptedKey = "conduit.dashboardLists.adopted.v1"

    /// The synced keys whose values belong to one dashboard.
    static let dashboardScopedSyncKeys: Set<String> = [
        "bots.order", "groups.order", "chats.pinned_order", "app.hidden_chat_projects", HiddenChatSources.syncKey, BotCategories.syncKey,
        BotCategories.roomSyncKey, ChatCategories.syncKey, ProjectOrder.syncKey,
        StudioRoomChoicesStore.syncKey,
    ]
}
