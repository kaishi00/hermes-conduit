//
//  AppState+PinSync.swift
//  Conduit
//
//  Pinned chats kept on the phone and on the host (SessionPinSync), and
//  the replies pinned in a chat. Moved out of AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Pins kept on the phone and on the host, and pinned replies

    func restorePinnedSessions(for profile: String) {
        pinnedSessionIDs = pinnedSessionIDsByProfile[profile] ?? []
    }

    func persistPinnedSessions() {
        guard let data = try? JSONEncoder().encode(pinnedSessionIDsByProfile) else { return }
        defaults.set(data, forKey: pinnedSessionIDsByProfileKey)
    }

    func persistPinnedReplies() {
        PinnedRepliesRevision.value &+= 1
        guard let data = try? JSONEncoder().encode(pinnedRepliesByDashboard) else { return }
        defaults.set(data, forKey: pinnedRepliesByDashboardKey)
    }

    /// Reads the pins kept per dashboard and profile. Pins kept per profile
    /// alone, by builds that cleared them on every dashboard switch, are the
    /// dashboard selected at launch's: they move there once.
    func loadPinnedReplies(adoptingLegacyInto dashboardID: UUID?) {
        if let data = defaults.data(forKey: pinnedRepliesByDashboardKey),
           let stored = try? JSONDecoder().decode([String: [String: [PinnedReply]]].self, from: data) {
            pinnedRepliesByDashboard = stored
        }
        guard let data = defaults.data(forKey: pinnedRepliesByProfileKey) else { return }
        defaults.removeObject(forKey: pinnedRepliesByProfileKey)
        guard let legacy = try? JSONDecoder().decode([String: [PinnedReply]].self, from: data),
              !legacy.isEmpty else { return }
        let bucket = Self.dashboardPreferenceBucket(dashboardID)
        var kept = pinnedRepliesByDashboard[bucket] ?? [:]
        for (profile, pins) in legacy where kept[profile] == nil {
            kept[profile] = pins
        }
        pinnedRepliesByDashboard[bucket] = kept
        persistPinnedReplies()
    }

    /// Pins kept before any dashboard was saved belong to the first one.
    func adoptUnscopedPinnedReplies(into dashboardID: UUID) {
        let unscoped = Self.dashboardPreferenceBucket(nil)
        guard let pins = pinnedRepliesByDashboard.removeValue(forKey: unscoped) else { return }
        let bucket = Self.dashboardPreferenceBucket(dashboardID)
        pinnedRepliesByDashboard[bucket] = (pinnedRepliesByDashboard[bucket] ?? [:]).merging(pins) { kept, _ in kept }
        persistPinnedReplies()
    }

    /// The open chat's pins are kept under its own dashboard and profile:
    /// another combined dashboard's chat opened in place keeps them there.
    var openChatPinOwner: PinnedReplyOwner {
        PinnedReplyOwner(
            dashboard: Self.dashboardPreferenceBucket(composerOwnerDashboardID),
            profile: composerOwnerProfile
        )
    }

    /// The pins of the dashboard on screen's profile in use (the overview's).
    var screenPinOwner: PinnedReplyOwner {
        PinnedReplyOwner(dashboard: Self.dashboardPreferenceBucket(activeDashboardID), profile: activeProfile)
    }

    func pinnedReplies(of owner: PinnedReplyOwner) -> [PinnedReply] {
        pinnedRepliesByDashboard[owner.dashboard]?[owner.profile] ?? []
    }

    func setPinnedReplies(_ pins: [PinnedReply], of owner: PinnedReplyOwner) {
        var bucket = pinnedRepliesByDashboard[owner.dashboard] ?? [:]
        bucket[owner.profile] = pins.isEmpty ? nil : pins
        pinnedRepliesByDashboard[owner.dashboard] = bucket.isEmpty ? nil : bucket
    }

    /// The open chat's pinned replies and the rows they show, worked out
    /// once per transcript, pin or catalog change: the rows read them on
    /// every publish, streaming included.
    var pinnedRepliesForOpenChat: (pins: [PinnedReply], messageIDs: Set<String>) {
        guard canPinReplies, let active = activeSessionId else { return ([], []) }
        let owner = openChatPinOwner
        let stored = pinnedReplies(of: owner)
        guard !stored.isEmpty else { return ([], []) }
        let key = OpenChatPinnedRepliesKey(
            owner: owner,
            active: active,
            stored: stored,
            transcriptRevision: chatTranscriptRevision,
            sessionsRevision: sessionsRevision,
            cronSessionsRevision: cronSessionsRevision,
            identityRevision: chatOnScreenRuntime?.conversationIdentityIndex.revision ?? 0,
            identityIndex: chatOnScreenRuntime.map { ObjectIdentifier($0.conversationIdentityIndex) }
        )
        if let cached = openChatPinnedRepliesCache, cached.key == key { return cached.value }
        let own = openChatPinIDs().own
        let pins = PinnedReplies.barOrder(stored.filter { pinBelongs($0, toOwnIDs: own) }, in: messages)
        let value = (pins: pins, messageIDs: PinnedReplies.pinnedMessageIDs(pins, in: messages))
        openChatPinnedRepliesCache = (key, value)
        return value
    }

    /// The id a pin made now is kept under (the chat's row id, else its
    /// durable id, else the open id), and every id the open chat is known
    /// by. Never its row's alternate ids, which another row can share, so
    /// another chat's pins never show in this one's bar. Runs in the open
    /// chat's own runtime scope so a far chat resolves against its own
    /// dashboard's catalog and identity index.
    func openChatPinIDs() -> (store: String, own: Set<String>) {
        guard let active = activeSessionId, !active.isEmpty else { return ("", []) }
        let isFar = farChat != nil
        let targetProfile = composerOwnerProfile
        return onChatRuntimeValue(unreachable: (active, [active])) {
            let matchesRuntimeProfile = !isFar || activeProfile == targetProfile
            let durable = (matchesRuntimeProfile ? confirmedDurableSessionID(forRuntime: active) : nil)
                ?? confirmedDurableSessionID(forRuntime: active, profile: targetProfile)
            let summary: SessionSummary?
            var own: Set<String>
            if matchesRuntimeProfile {
                summary = isFar ? uncachedActiveChatSessionSummary(includingCronRuns: false) : activeChatSessionSummary
                own = chatOwnSessionIDs(for: active, includingCronRuns: !isFar)
            } else {
                summary = nil
                own = []
            }
            own.insert(active)
            if let durable { own.insert(durable) }
            if let summary {
                own.insert(summary.id)
                if let stored = summary.storedSessionId { own.insert(stored) }
            }
            return (summary?.id ?? durable ?? active, own)
        }
    }

    /// Whether a pin belongs to the chat known by `ownIDs`: its id is one
    /// of them, or a runtime id Hermes has since confirmed as one on this
    /// chat's own dashboard.
    func pinBelongs(_ pin: PinnedReply, toOwnIDs ownIDs: Set<String>) -> Bool {
        if ownIDs.contains(pin.sessionID) { return true }
        let targetProfile = composerOwnerProfile
        return onChatRuntimeValue(unreachable: false) {
            let matchesRuntimeProfile = farChat == nil || activeProfile == targetProfile
            let durable = (matchesRuntimeProfile ? confirmedDurableSessionID(forRuntime: pin.sessionID) : nil)
                ?? confirmedDurableSessionID(forRuntime: pin.sessionID, profile: targetProfile)
            guard let durable else { return false }
            return ownIDs.contains(durable)
        }
    }

    /// Signed out or reset: pinned replies belong to the chats that went.
    func clearPinnedReplies() {
        pinnedRepliesByDashboard = [:]
        pendingPinnedReplyReveal = nil
        defaults.removeObject(forKey: pinnedRepliesByDashboardKey)
        defaults.removeObject(forKey: pinnedRepliesByProfileKey)
    }

    /// One dashboard's pinned replies go (its sign-out, or another account
    /// signing in to it); every other dashboard keeps its own.
    func clearPinnedReplies(inDashboard dashboardID: UUID?) {
        let bucket = Self.dashboardPreferenceBucket(dashboardID)
        guard pinnedRepliesByDashboard[bucket] != nil else { return }
        pinnedRepliesByDashboard.removeValue(forKey: bucket)
        if composerOwnerDashboardID == dashboardID || activeDashboardID == dashboardID {
            pendingPinnedReplyReveal = nil
        }
        persistPinnedReplies()
    }

    func pinID(for session: SessionSummary) -> String {
        SessionPinSync.pinID(for: session)
    }

    func persistHostPinSyncState() {
        if sessionPinSync.adopted.isEmpty {
            defaults.removeObject(forKey: hostPinsAdoptedKey)
        } else {
            defaults.set(sessionPinSync.adopted.sorted(), forKey: hostPinsAdoptedKey)
        }
        if sessionPinSync.phoneOnly.isEmpty {
            defaults.removeObject(forKey: phoneOnlyPinsKey)
            defaults.removeObject(forKey: phoneOnlyPinnedKey)
        } else {
            defaults.set(sessionPinSync.phoneOnly.sorted(), forKey: phoneOnlyPinsKey)
            // Written even when empty: a missing list reads as marks saved
            // before their values were (issue 4192).
            defaults.set(sessionPinSync.phoneOnlyPinned.sorted(), forKey: phoneOnlyPinnedKey)
        }
        // Kept across launches, so a listed row's old flag can't repaint a
        // pin or unpin this phone wrote (issue 4110).
        if sessionPinSync.writeLedger.isEmpty {
            defaults.removeObject(forKey: hostPinWriteLedgerKey)
        } else {
            defaults.set(sessionPinSync.writeLedger.sorted(), forKey: hostPinWriteLedgerKey)
        }
    }

    /// Records a pin write and saves the ledger with it, so the protection
    /// survives a relaunch (issue 4110).
    @discardableResult
    func recordHostPinWrite(pinID: String, profile: String, pinned: Bool, at date: Date = Date()) -> UInt64 {
        let generation = sessionPinSync.recordWrite(pinID: pinID, profile: profile, pinned: pinned, at: date)
        persistHostPinSyncState()
        return generation
    }

    /// Hermes didn't take this chat's pin change, so the pin stays as set,
    /// on the phone, instead of flipping back. A listing that landed while
    /// a slow failure was in flight may already have flipped it; the
    /// failed write's value is put back. Returns false when a newer write
    /// replaced this one, which then decides.
    @discardableResult
    func keepPinOnPhone(_ pinID: String, profile: String, generation: UInt64, pinned: Bool) -> Bool {
        guard sessionPinSync.keepOnPhone(pinID: pinID, profile: profile, generation: generation) else { return false }
        persistHostPinSyncState()
        let pins = pinnedSessionIDsByProfile[profile] ?? []
        if pinned, !pins.contains(pinID) {
            storePins(pins + [pinID], profile: profile)
            publishWidgetSnapshot()
        } else if !pinned, pins.contains(pinID) {
            storePins(pins.filter { $0 != pinID }, profile: profile)
            publishWidgetSnapshot()
        }
        return true
    }

    /// Says for a moment that a pin change stayed on this phone, and why.
    func showPinSyncNotice(for error: Error, pinned: Bool) {
        publishNotice(PinSyncNotice(error: error, pinned: pinned))
    }

    func dismissPinSyncNotice(_ id: UUID) {
        guard pinSyncNotice?.id == id else { return }
        pinSyncNotice = nil
    }

    /// The phone's pins are gone, so no host owns them any more: the next
    /// listing takes the host's pins as they are. A dashboard switch keeps
    /// the write ledger, whose keys name their host, so switching back keeps
    /// the protection (issue 4110), and the phone-only marks with the value
    /// each keeps on the phone, which the host's listing puts back in the
    /// local list the switch cleared (issue 4192).
    func resetHostPins(keepingWriteLedger: Bool = false) {
        sessionPinSync.reset(keepingWriteLedger: keepingWriteLedger)
        defaults.removeObject(forKey: hostPinsAdoptedKey)
        if !keepingWriteLedger {
            defaults.removeObject(forKey: phoneOnlyPinsKey)
            defaults.removeObject(forKey: phoneOnlyPinnedKey)
            defaults.removeObject(forKey: hostPinWriteLedgerKey)
        }
    }

    /// The values of phone-only marks saved before their values were: the
    /// local pin list they describe, as a mark didn't outlive a dashboard
    /// switch then (issue 4192).
    nonisolated static func legacyPhoneOnlyPinned(_ phoneOnly: Set<String>, pins: [String: [String]]) -> Set<String> {
        phoneOnly.filter { entry in
            let parts = entry.split(separator: "\u{1F}", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return false }
            return pins[String(parts[1])]?.contains(String(parts[2])) ?? false
        }
    }

    /// Folds Hermes' `pinned` flag from rows fetched just now into the
    /// profile's pins, and sends phone-only pins up the first time the host
    /// reports the flag (#555). A host without the flag changes nothing.
    func applyHostPins(_ listed: [SessionSummary], profile: String, using bridge: DashboardTicketBridge) {
        sessionPinSync.setHost(bridge.baseURL)
        let current = pinnedSessionIDsByProfile[profile] ?? []
        let adoptedBefore = sessionPinSync.adopted
        let ledgerBefore = sessionPinSync.writeLedger
        let outcome = sessionPinSync.reconcile(pins: current, listed: listed, profile: profile)
        if sessionPinSync.adopted != adoptedBefore { persistHostPinSyncState() }
        if outcome.pins != current { storePins(outcome.pins, profile: profile) }
        for upload in outcome.uploads {
            let generation = sessionPinSync.recordWrite(pinID: upload.pinID, profile: profile, pinned: true)
            enqueueHostPinWrite { [weak self] in
                // Another host's sync starts over; nothing here is its.
                guard let self, self.sessionPinSync.host == bridge.baseURL else { return }
                do {
                    try await self.sendHostPin(upload.hostID, pinned: true, profile: profile, using: bridge)
                    guard self.sessionPinSync.host == bridge.baseURL else { return }
                    self.sessionPinSync.uploadSucceeded(pinID: upload.pinID, profile: profile)
                } catch let error where SessionMutationIdentity.isRefusal(error) {
                    sessionCatalogLog.notice("Pin upload kept on phone: \(LogRedaction.describing(error), privacy: .public)")
                    guard self.sessionPinSync.host == bridge.baseURL else { return }
                    self.keepPinOnPhone(upload.pinID, profile: profile, generation: generation, pinned: true)
                } catch DashboardTicketBridgeError.http(status: let status, detail: _) where status == 404 || status == 410 {
                    // The chat is gone from the host; so is its pin.
                    guard self.sessionPinSync.host == bridge.baseURL else { return }
                    self.dropGoneChatPin(pinID: upload.pinID, profile: profile, generation: generation)
                } catch {
                    // Its pending value holds off a resend until it lapses.
                    sessionCatalogLog.notice("Pin upload failed: \(LogRedaction.describing(error), privacy: .public)")
                }
            }
        }
        // First sync can upload many pins; save the ledger once, not per pin.
        if sessionPinSync.writeLedger != ledgerBefore { persistHostPinSyncState() }
    }

    /// Pin writes go out one at a time, in the order they were made, so the
    /// newest one for a chat is the one Hermes keeps.
    func enqueueHostPinWrite(_ write: @escaping @MainActor () async -> Void) {
        let previous = hostPinWriteChain
        hostPinWriteChain = Task { @MainActor in
            await previous?.value
            await write()
        }
    }

    func storePins(_ pins: [String], profile: String) {
        let unpinned = Set(pinnedSessionIDsByProfile[profile] ?? []).subtracting(pins)
        if !unpinned.isEmpty { dropFromPinnedChatOrder(unpinned, profile: profile) }
        pinnedSessionIDsByProfile[profile] = pins
        if profile == activeProfile { pinnedSessionIDs = pins }
        persistPinnedSessions()
    }

    /// Writes Hermes' pin flag, which Desktop shows and changes too.
    func sendHostPin(_ hostID: String, pinned: Bool, profile: String, using bridge: DashboardTicketBridge) async throws {
        try await sendSessionMutation(hostID, body: ["pinned": pinned], profile: profile, bridge: bridge)
    }

    /// Hermes answered 404/410 for this chat's pin write: it is gone there,
    /// so its pin leaves the phone and the write ledger's key goes with it.
    /// A reused session id then starts trusted instead of carrying a dead
    /// entry forever (issue 4133). Returns false when a newer write replaced
    /// this one, which then decides.
    @discardableResult
    func dropGoneChatPin(pinID: String, profile: String, generation: UInt64) -> Bool {
        guard sessionPinSync.discardWrite(pinID: pinID, profile: profile, generation: generation) else { return false }
        sessionPinSync.forgetWrite(pinID: pinID, profile: profile)
        persistHostPinSyncState()
        let pins = pinnedSessionIDsByProfile[profile] ?? []
        if pins.contains(pinID) {
            storePins(pins.filter { $0 != pinID }, profile: profile)
            publishWidgetSnapshot()
        }
        return true
    }

    /// An unpin Hermes answered as a gone chat (404/410): the chat's pin and
    /// ledger key go as a delete's would, but no ledger key is left to hold
    /// the cached row's old flag off, so the mark keeps it from putting the
    /// pin back until a listing shows the pin again (issue 4161).
    @discardableResult
    func dropGoneChatUnpin(pinID: String, profile: String, generation: UInt64) -> Bool {
        guard dropGoneChatPin(pinID: pinID, profile: profile, generation: generation) else { return false }
        sessionPinSync.noteGoneUnpin(pinID: pinID, profile: profile)
        return true
    }

    /// A chat deleted here: nothing is left for the phone-only mark or the
    /// write ledger's key to protect, and a session id the host reuses
    /// starts trusted (issue 4133). `host` is the deleting bridge's, for a
    /// delete before the launch's first pin listing set the sync host.
    func forgetDeletedChatPin(_ session: SessionSummary, profile: String, host: String? = nil) {
        let pinID = pinID(for: session)
        let clearedPhoneOnly = sessionPinSync.clearPhoneOnly(pinID: pinID, profile: profile, host: host)
        let forgotWrite = sessionPinSync.forgetWrite(pinID: pinID, profile: profile, host: host)
        if clearedPhoneOnly || forgotWrite { persistHostPinSyncState() }
    }

    /// `unpinOnHost`: also clear Hermes' flag, so a chat restored later
    /// doesn't come back pinned (an archived row keeps its flag there).
    func removePinnedState(for session: SessionSummary, unpinOnHost: Bool = false) {
        let profile = activeProfile
        let wasPinned = isSessionPinned(session)
        let ids = SessionPinSync.pinIDs(for: session)
        pinnedSessionIDs.removeAll { ids.contains($0) }
        pinnedSessionIDsByProfile[profile] = pinnedSessionIDs
        persistPinnedSessions()
        dropFromPinnedChatOrder(ids, profile: profile)
        if !unpinOnHost {
            // Deleted: nothing is left for the mark or the write ledger's key
            // to protect, and a reused session id should start trusted.
            forgetDeletedChatPin(session, profile: profile, host: dashboardTicketBridge?.baseURL)
        }
        guard unpinOnHost else { return }
        unpinArchivedChat(session, profile: profile, wasPinned: wasPinned, using: dashboardTicketBridge)
    }

    /// An archived chat's pin: Hermes' flag is cleared too, so a restore
    /// doesn't bring it back pinned (an archived row keeps its flag there),
    /// on the profile in use and for another profile's row archived from
    /// All. A phone-only chat keeps its mark, so listings leave the removal
    /// be, and its kept value turns to unpinned, so a listing doesn't pin
    /// it again; `bridge`'s host notes it before the launch's first pin
    /// listing set the sync host.
    func unpinArchivedChat(_ session: SessionSummary, profile: String, wasPinned: Bool, using bridge: DashboardTicketBridge?) {
        let pinID = pinID(for: session)
        if sessionPinSync.notePhoneOnlyValue(pinID: pinID, profile: profile, pinned: false, host: bridge?.baseURL) {
            persistHostPinSyncState()
        }
        // As a toggle's: a row's own `pinned` flag is proof this host
        // reports the flag for a profile whose list wasn't read yet (issue
        // 4186), and the live bridge seeds the sync host.
        guard wasPinned, let bridge else { return }
        if session.isPinned != nil, sessionPinSync.host != bridge.baseURL {
            sessionPinSync.setHost(bridge.baseURL)
        }
        guard sessionPinSync.supportsPins(profile: profile, host: bridge.baseURL)
                || (session.isPinned != nil && sessionPinSync.host == bridge.baseURL),
              !sessionPinSync.isPhoneOnly(pinID: pinID, profile: profile) else { return }
        let generation = recordHostPinWrite(pinID: pinID, profile: profile, pinned: false)
        enqueueHostPinWrite { [weak self] in
            // Sent even after a dashboard switch moved the sync host: the
            // write names its chat and goes to the chat's own dashboard, and
            // one dropped here left Hermes' flag set, so a restore brought
            // the archived chat back pinned (issue 4235). Only what it
            // changes in the sync state below is the current host's alone.
            guard let self else { return }
            do {
                try await self.sendHostPin(session.id, pinned: false, profile: profile, using: bridge)
            } catch DashboardTicketBridgeError.http(status: let status, detail: _) where status == 404 || status == 410 {
                // The chat is gone from the host; its pin and ledger key go
                // with it, as a refused upload's do (issue 4133).
                guard self.sessionPinSync.host == bridge.baseURL else { return }
                self.dropGoneChatUnpin(pinID: pinID, profile: profile, generation: generation)
            } catch let error where SessionMutationIdentity.isRefusal(error) {
                sessionCatalogLog.notice("Pin clear kept on phone: \(LogRedaction.describing(error), privacy: .public)")
                guard self.sessionPinSync.host == bridge.baseURL else { return }
                self.keepPinOnPhone(pinID, profile: profile, generation: generation, pinned: false)
            } catch {
                sessionCatalogLog.notice("Pin clear failed: \(LogRedaction.describing(error), privacy: .public)")
            }
        }
    }
}
