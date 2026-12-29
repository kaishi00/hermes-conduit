//
//  AppState+PhoneSync.swift
//  Conduit
//
//  When calendar, reminders, Focus and phone status sync, and with which
//  connection. EventKit can't wake Conduit when the calendar changes, so a
//  pass rides every moment Conduit runs anyway: connecting to the host,
//  coming to the foreground, sending a message, the calendar changing while
//  Conduit is open, a Focus turning on or off, a background refresh, a
//  push from the host saying Hermes asked for a change, and a location
//  wake whose Focus read finds it changed. Everything goes only
//  to the dashboard and profile sharing was turned on for, over that
//  dashboard's own connection: never through the push relay.
//

import BackgroundTasks
import Foundation
import OSLog
import UIKit

enum PhoneSyncReason: String {
    case connected
    case foreground
    case messageSent
    case calendarChanged
    case focusChanged
    case backgroundRefresh
    case push
    case answered
    case manual
    case turnedOn
    case voiceCall
}

extension AppState {
    static let phoneSyncCapability = "phone-sync"
    /// Plugin 0.30.0: alarms and timers, and picked people.
    static let phoneAlarmsCapability = "phone-alarms"
    static let phoneContactsCapability = "phone-contacts"
    /// Plugin 0.159.0: Shortcuts Hermes can run.
    static let phoneShortcutsCapability = "phone-shortcuts"
    /// Plugin 0.160.0: contacts Hermes asks to add, change or delete.
    static let phoneContactEditsCapability = "phone-contact-edits"
    /// A picked person's birthday in another calendar and anniversary, each
    /// shared on its own switch.
    static let phoneContactDatesCapability = "phone-contact-dates"
    /// Plugin 0.161.0: photo descriptions Hermes searches, and a photo sent on a yes.
    static let phonePhotosCapability = "phone-photos"
    /// Plugin 0.167.0: the phone's state goes with each message sent from
    /// Conduit, when the user lets it (issue 888).
    static let phoneTurnStatusCapability = "phone-turn-status"
    /// Plugin 0.194.0: the host's other profiles paired with this iPhone
    /// read the calendar, phone data and health when the user lets them.
    static let phoneHealthProfilesCapability = "phone-health-profiles"
    static let phoneSyncTaskIdentifier = "com.milim.relay.phone-sync"
    static let phoneChangesPushType = "phone.changes"
    static let phoneSyncLog = Logger(subsystem: "com.milim.relay", category: "phone-sync")

    /// Settings shows the page once the host's plugin serves it, or while
    /// sharing is on (so it can be turned off when the plugin went away).
    var showsPhoneSettings: Bool {
        notifierPlugin.reports(Self.phoneSyncCapability) || phoneSync.preferences.isOn
    }

    /// Runs a pass when sharing is on and its dashboard is the one in use.
    @discardableResult
    func runPhoneSync(reason: PhoneSyncReason) async -> PhoneSyncEngine.Outcome {
        await finishPhoneDeletionLeftOnHost()
        let started = Date()
        let engine = phoneSync
        let preferences = engine.preferences
        guard preferences.isOn, let destination = preferences.destination else { return .off }
        if engine.state.pause == .otherDashboard,
           activeDashboardID == nil || activeDashboardID == destination.dashboardID
            || contextUploadBridge(for: destination.dashboardID) != nil {
            engine.note(nil)
        }
        // Frequent moments that are rarely news: a pass at most every half
        // minute, longer in Low Power or Low Data Mode (ContextUploadPolicy).
        let spacing = ContextUploadPolicy.phoneSpacing(for: reason, conditions: deviceConditions())
        guard ContextUploadPolicy.isDue(lastAttempt: engine.state.lastAttempt, spacing: spacing, now: Date()) else {
            return .unfinished
        }
        let inBackground = !PhoneScenePresence.isInForeground
        if destination.dashboardID == dashboardIDOnScreen, dashboardTicketBridge == nil, inBackground {
            for _ in 0..<10 where dashboardTicketBridge == nil {
                try? await Task.sleep(for: .seconds(1))
            }
        }
        guard dashboardIDOnScreen != nil else { return .unfinished }
        // Its dashboard's connection: the one on screen's, or its kept one
        // beside it in a combined group, so no switch is needed. Neither:
        // paused until it's in use again (or kept), or not connected yet.
        guard let bridge = contextUploadBridge(for: destination.dashboardID) else {
            guard destination.dashboardID == dashboardIDOnScreen else {
                engine.note(.otherDashboard)
                return .paused(.otherDashboard)
            }
            return .unfinished
        }
        let deadline = inBackground ? started.addingTimeInterval(25) : Date().addingTimeInterval(60)
        guard engine.preferences.isOn, engine.preferences.destination == destination else { return .off }
        let profile = destination.profile
        let keepalive = ContextUploadPolicy.phoneKeepalive(for: reason)
        let outcome = await engine.sync(deadline: deadline, keepalive: keepalive) { [weak self] path, method, body in
            guard let self, bridge === self.contextUploadBridge(for: destination.dashboardID) else {
                throw DashboardTicketBridgeError.notReady
            }
            return try await bridge.requestJSON(
                path: DashboardPath.withProfile(path, profile: profile),
                method: method,
                body: body,
                timeoutMilliseconds: max(1_000, min(30_000, Int(deadline.timeIntervalSinceNow * 1_000)))
            )
        }
        Self.phoneSyncLog.info("Phone sync (\(reason.rawValue, privacy: .public)): \(String(describing: outcome), privacy: .private)")
        return outcome
    }

    /// Reads the Focus iOS has now and, when it isn't what the host last
    /// took (an end the Focus filter missed while Conduit wasn't running, or
    /// one a send before couldn't deliver), sends it at once, in background
    /// time of its own. For wakes that run no pass of their own.
    func sendFocusIfChanged() async {
        let preferences = phoneSync.preferences
        guard preferences.isOn, preferences.focus else { return }
        let endBackground = BackgroundTaskHold.begin("conduit.phone.focus")
        defer { endBackground() }
        // Capped as the filter's own share is: a read that stalls doesn't
        // hold the wake's background time to its end.
        let read = FocusRead()
        await HermesFocusFilter.bounded(timeout: HermesFocusFilter.shareTimeout) { [weak self] in
            read.changed = await self?.phoneSync.refreshFocus() ?? false
        }
        guard read.changed || phoneSync.focusUnsent else { return }
        await runPhoneSync(reason: .focusChanged)
    }

    /// Turns sharing on for the dashboard and profile in use, with these
    /// choices. Asks iOS for calendar, reminders and motion access first.
    func turnOnPhoneSync(_ requested: PhoneSyncPreferences) async throws {
        var choices = requested
        guard let dashboardID = activeDashboardID, let baseURL = connection?.baseUrl else {
            throw DashboardTicketBridgeError.notReady
        }
        if let error = await finishPhoneDeletionLeftOnHost(), PhoneSyncPendingDeletion.owed(on: dashboardID) != nil {
            throw error
        }
        Self.phoneUpdateGeneration += 1
        try await phoneSync.calendarSource.requestAccess(calendar: choices.calendar, reminders: choices.reminders)
        if choices.status { await phoneSync.statusSource.requestMotionAccess() }
        if choices.alarms {
            // A no to alarms (or no AlarmKit) still turns on the rest the user agreed to.
            do { try await phoneSync.alarmSource.requestAccess() } catch is PhoneAlarmError { choices.alarms = false }
        }
        // Changing contacts writes to them: ask for Contacts access once, as a change of choices does.
        if choices.contactsEdit, phoneSync.contactsAccess == .notAsked {
            await phoneSync.requestContactsAccess()
        }
        // A no to Photos still turns on the rest.
        if choices.photos, !(await phoneSync.photoSource.requestAccess()).canRead { choices.photos = false }
        guard activeDashboardID == dashboardID, connection?.baseUrl == baseURL else {
            throw DashboardTicketBridgeError.notReady
        }
        var preferences = choices
        // Each voice mode is asked for on its own, after sharing is on, as
        // sharing with the host's other profiles is.
        preferences.voiceReaders = nil
        preferences.otherProfiles = false
        preferences.destination = PhoneSyncDestination(dashboardID: dashboardID, profile: activeProfile,
                                                       host: URL(string: baseURL)?.host ?? baseURL)
        phoneSync.savePreferences(preferences)
        startPhoneObservers()
        Self.schedulePhoneSyncRefresh()
        Task { await runPhoneSync(reason: .turnedOn) }
    }

    /// Bumped by each change of what's shared, so an older one still
    /// waiting on an iOS permission prompt can't overwrite it.
    private static var phoneUpdateGeneration = 0

    /// Changes what's shared while sharing is on. New kinds ask iOS first.
    func updatePhoneSync(_ choices: PhoneSyncPreferences) async throws {
        let current = phoneSync.preferences
        guard let destination = current.destination else { return }
        Self.phoneUpdateGeneration += 1
        let mine = Self.phoneUpdateGeneration
        if choices.calendar != current.calendar || (choices.reminders && !current.reminders) {
            try await phoneSync.calendarSource.requestAccess(calendar: choices.calendar, reminders: choices.reminders)
        }
        if choices.status, !current.status { await phoneSync.statusSource.requestMotionAccess() }
        if choices.alarms, !current.alarms { try await phoneSync.alarmSource.requestAccess() }
        // Changing contacts writes to them: ask for Contacts access once.
        if choices.contactsEdit, !current.contactsEdit, phoneSync.contactsAccess == .notAsked {
            await phoneSync.requestContactsAccess()
        }
        if choices.photos, !current.photos, !(await phoneSync.photoSource.requestAccess()).canRead {
            throw PhoneSyncEngine.PhotosNotAllowed()
        }
        // A newer change, or turning sharing off, came in while iOS asked:
        // this one does nothing, its Photos off included.
        guard mine == Self.phoneUpdateGeneration, phoneSync.preferences.destination == destination else { return }
        var preferences = choices
        preferences.destination = destination
        // Voice is its own switch (setPhoneVoiceUse), not one of these choices.
        preferences.voiceReaders = phoneSync.preferences.voiceReaders
        guard preferences.sharesAnything else {
            // Nothing left shared is the narrowest sharing: like any other
            // narrowing, what the host holds goes too.
            await turnOffPhoneSync(deleteFromHost: true)
            return
        }
        // Their descriptions stay on the phone only while Photos is on:
        // forgotten as Photos off is saved, with nothing awaited between.
        if !preferences.photos, phoneSync.preferences.photos { phoneSync.photoSource.forget() }
        phoneSync.savePreferences(preferences)
        Task { await runPhoneSync(reason: .manual) }
    }

    /// Lets a live voice mode use the calendar and phone on a call, or not.
    func setPhoneVoiceUse(_ mode: LiveVoiceModeName, allowed: Bool) {
        var preferences = phoneSync.preferences
        guard preferences.isOn else { return }
        preferences.setVoiceUse(mode, allowed: allowed)
        phoneSync.savePreferences(preferences)
        // The host learns the choice too (sharing.voice_readers), for
        // Conduit for desktop's calls: the changed sharing makes the pass send.
        Task { await runPhoneSync(reason: .manual) }
    }

    /// Turns sharing off. With `deleteFromHost`, this phone's data is
    /// deleted on the host first; if the host can't be reached, the next
    /// connect to that dashboard deletes it.
    @discardableResult
    func turnOffPhoneSync(deleteFromHost: Bool) async -> Bool {
        Self.phoneUpdateGeneration += 1
        let destination = phoneSync.preferences.destination
        let deviceID = phoneSync.readStateIfNeeded() ? phoneSync.state.deviceID : nil
        var request: PhoneSyncEngine.Request?
        if deleteFromHost, let destination, activeDashboardID == destination.dashboardID,
           let bridge = dashboardTicketBridge {
            request = { path, method, body in
                try await bridge.requestJSON(path: DashboardPath.withProfile(path, profile: destination.profile),
                                             method: method, body: body)
            }
        }
        phoneSync.savePreferences(PhoneSyncPreferences())
        HealthVoiceReadLog.clear(key: HealthVoiceReadLog.phoneStorageKey)
        let deleted = await phoneSync.turnOff(deleteFromHost: request)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.phoneSyncTaskIdentifier)
        if deleteFromHost, !deleted, let destination, let deviceID {
            PhoneSyncPendingDeletion(dashboardID: destination.dashboardID, profile: destination.profile,
                                     deviceID: deviceID).save()
        }
        return deleted || !deleteFromHost
    }

    @discardableResult
    func finishPhoneDeletionLeftOnHost() async -> Error? {
        guard let activeDashboardID, let pending = PhoneSyncPendingDeletion.owed(on: activeDashboardID) else { return nil }
        guard let bridge = dashboardTicketBridge else { return DashboardTicketBridgeError.notReady }
        do {
            _ = try await bridge.requestJSON(
                path: DashboardPath.withProfile("\(PhoneSyncEngine.base)/wipe", profile: pending.profile),
                method: "POST", body: ["device_id": pending.deviceID])
            pending.clear()
        } catch DashboardTicketBridgeError.http(let status, let detail)
                    where status == 404 && !DashboardTicketBridgeError.isPluginOffDetail(detail) {
            // A profile that turned the plugin off deleted nothing: it waits.
            pending.clear()
        } catch {
            Self.phoneSyncLog.info("Phone data deletion still pending: \(LogRedaction.redactingURLs(PhoneSyncEngine.describe(error)), privacy: .public)")
            return error
        }
        return nil
    }

    // MARK: Changes from Hermes

    /// The user's answer to a change card; reported to the host right away.
    func answerPhoneChange(_ prompt: PhoneChangePrompt, approve: Bool) async {
        await phoneSync.answer(prompt, approve: approve)
        await runPhoneSync(reason: .answered)
    }

    /// A change the user approved on a Pulse card (Add on a suggestion, or
    /// its Undo): this phone applies it without its own card, as it does an
    /// answered one, and says how it went right away. On another device,
    /// or after 15 minutes, the phone asks as usual. Returns how the last
    /// pass went, so the card can say when this phone didn't get it yet.
    /// `kind` is what the card showed: a change of another kind under the
    /// same id gets the phone's own card.
    @discardableResult
    /// `sharing` is phoneSync.sharingSession when the user tapped.
    func applyPulseApproval(_ changeID: String, kind: PhoneChange.Kind, sharing: Int) async -> PhoneSyncEngine.Outcome {
        await phoneSync.approveFromCard(changeID, kind: kind, sharing: sharing)
        let outcome = await runPhoneSync(reason: .answered)
        // Applied when that pass took it from the host: the next one says so.
        if phoneSync.state.unreported.contains(where: { $0.id == changeID }) {
            return await runPhoneSync(reason: .answered)
        }
        return outcome
    }

    /// As `applyPulseApproval`, for a card of the Pulse `dashboard` shows:
    /// another combined dashboard's, shown in place, is this phone's to
    /// apply when it shares with that dashboard (or with the same Hermes
    /// at the address on screen), and the pass runs through that
    /// dashboard's kept connection with no switch. Sharing with another
    /// Hermes, this phone never gets the change: `.off`, as with sharing
    /// off, and nothing is approved here.
    func applyPulseApproval(_ changeID: String, kind: PhoneChange.Kind, sharing: Int,
                            from dashboard: UUID?) async -> PhoneSyncEngine.Outcome {
        guard let dashboard, dashboard != dashboardIDOnScreen else {
            return await applyPulseApproval(changeID, kind: kind, sharing: sharing)
        }
        let destination = phoneSync.preferences.destination?.dashboardID
        guard let runtime = pulseApprovalRuntime(for: dashboard, sharingWith: destination) else {
            // Shared with that dashboard, whose kept connection went since
            // the tap: the approval waits here for the pass that dashboard
            // gets once it's on screen, as before.
            if destination == dashboard {
                return await applyPulseApproval(changeID, kind: kind, sharing: sharing)
            }
            return .off
        }
        return await actAcrossAwaits(onRuntime: runtime) {
            await applyPulseApproval(changeID, kind: kind, sharing: sharing)
        }
    }

    /// The runtime a phone change approved on `dashboard`'s Pulse is
    /// fetched through, this phone sharing with `destination`: that
    /// dashboard's own (the one on screen's, or its kept one), or the one
    /// on screen's when the phone shares with it and both are one Hermes.
    /// Nil when the phone shares with another Hermes, or with none.
    func pulseApprovalRuntime(for dashboard: UUID, sharingWith destination: UUID?) -> DashboardRuntime? {
        guard let destination else { return nil }
        if destination == dashboard { return runtime(for: dashboard) }
        // Twins by what the lists share, not by a Hermes id a host reports
        // of itself: one host's word never applies another's phone change.
        guard destination == dashboardIDOnScreen,
              combinedHermesTwins(of: dashboard, byRecordsOnly: true).contains(destination) else {
            return nil
        }
        return runtimeOnScreen
    }

    /// A push from the host about a change Hermes asked for. Returns once
    /// the pass is done, so a background wake can report how it went.
    @discardableResult
    func handlePhoneChangesPush(_ userInfo: [AnyHashable: Any]) async -> PhoneSyncEngine.Outcome? {
        guard Self.isPhoneChangesPush(userInfo) else { return nil }
        // The same wake carries confirmations Hermes asks to present,
        // exchanged alongside the phone sync rather than ahead of it. A
        // background wake has about 30 seconds to report: no profile's
        // exchange starts past 15, and the wake waits for them until 25.
        // One still running then (a slow host) carries on unwaited.
        let woke = Date()
        let presented = Task { await syncPresentedScreens(everyProfile: true, deadline: woke.addingTimeInterval(15)) }
        // Every wake sends the status, so the host's conduit_phone `fresh`
        // sees a new reading even when nothing changed (issue 888).
        phoneSync.sendStatusOnNextPass()
        let outcome = await runPhoneSync(reason: .push)
        await Self.wait(for: presented, until: woke.addingTimeInterval(25))
        return outcome
    }

    /// Waits for `work` until `limit`, whichever comes first; past it the
    /// work carries on, unwaited.
    static func wait(for work: Task<Void, Never>, until limit: Date) async {
        let gate = PushWaitGate()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Task { @MainActor in
                await work.value
                gate.pass(continuation)
            }
            Task { @MainActor in
                let seconds = max(0, limit.timeIntervalSinceNow)
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                gate.pass(continuation)
            }
        }
    }

    nonisolated static func isPhoneChangesPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        let routing = (userInfo["conduit"] as? [String: Any])
            ?? ((userInfo["body"] as? [String: Any])?["conduit"] as? [String: Any])
        return routing?["type"] as? String == "phone.changes"
    }

    // MARK: Observers and background refresh

    /// The calendar changing while Conduit runs, and Focus filters.
    func startPhoneObservers() {
        guard phoneSync.preferences.isOn else { return }
        phoneSync.calendarSource.startObservingChanges { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleCalendarChangedPhoneSync()
            }
        }
    }

    /// Coalesces EventKit change bursts into a single sync after `delay`.
    func scheduleCalendarChangedPhoneSync(delay: Duration = .seconds(5)) {
        phoneCalendarDebounceTask?.cancel()
        phoneCalendarDebounceTask = Task { @MainActor [weak self] in
            do {
                // EventKit reports a burst of changes at once.
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.phoneCalendarDebounceTask = nil
            await self.runPhoneSync(reason: .calendarChanged)
        }
    }

    static func registerPhoneSyncTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: phoneSyncTaskIdentifier, using: nil) { task in
            Task { @MainActor in
                schedulePhoneSyncRefresh()
                let app = AppStateRuntimeRegistry.shared.appState
                // The expiration handler is in place before the work starts.
                let running = PhoneRefreshRun()
                task.expirationHandler = { running.expire() }
                let work = Task { await app.runPhoneSync(reason: .backgroundRefresh) }
                running.start(work)
                let outcome = await work.value
                if case .failed = outcome {
                    task.setTaskCompleted(success: false)
                } else {
                    task.setTaskCompleted(success: true)
                }
            }
        }
    }

    static func schedulePhoneSyncRefresh() {
        guard PhoneSyncPreferences.load().isOn else { return }
        let request = BGAppRefreshTaskRequest(identifier: phoneSyncTaskIdentifier)
        request.earliestBeginDate = Date().addingTimeInterval(3600)
        try? BGTaskScheduler.shared.submit(request)
    }

    func resumePhoneSyncAtLaunch() {
        guard phoneSync.preferences.isOn else { return }
        startPhoneObservers()
        Self.schedulePhoneSyncRefresh()
    }
}

/// The background refresh's pass, cancelled when iOS says time is up, even
/// if that happens before the pass started.
private final class PhoneRefreshRun: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<PhoneSyncEngine.Outcome, Never>?
    private var expired = false

    func start(_ task: Task<PhoneSyncEngine.Outcome, Never>) {
        let cancel = lock.withLock { () -> Bool in
            self.task = task
            return expired
        }
        if cancel { task.cancel() }
    }

    func expire() {
        let task = lock.withLock { () -> Task<PhoneSyncEngine.Outcome, Never>? in
            expired = true
            return self.task
        }
        task?.cancel()
    }
}

/// Lets the first of the work and the limit end a push's wait.
@MainActor
private final class PushWaitGate {
    private var passed = false

    func pass(_ continuation: CheckedContinuation<Void, Never>) {
        guard !passed else { return }
        passed = true
        continuation.resume()
    }
}

/// Whether a wake's capped Focus read kept something new.
@MainActor
private final class FocusRead {
    var changed = false
}
