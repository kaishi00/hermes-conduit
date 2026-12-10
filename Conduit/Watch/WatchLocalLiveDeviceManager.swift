//
//  WatchLocalLiveDeviceManager.swift
//  Conduit
//
//  Keeps one Watch registered as a Local Live device while the app runs
//  (watch_local_live_devices.py on the Hermes host): the device is stored,
//  shared with the Watch in its application context, and refreshed before
//  it expires — on launch, when the active dashboard or profile changes,
//  and whenever the setting is turned on. The registration asks the host
//  the same questions the phone's own Local Live call asks (the plan's
//  greeting and end phrases), so the device's calls open with exactly what
//  a call started through this phone would.
//

import Foundation

@MainActor
final class WatchLocalLiveDeviceManager: ObservableObject {
    static let shared = WatchLocalLiveDeviceManager()

    static let storedDeviceKey = "watchLocalLive.device"
    static let settingKey = "watchLocalLive.deviceStartEnabled"
    /// On by default: the Watch's Local Live starts fast the moment the
    /// feature ships, and the user can turn it off in Settings.
    static var enabled: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: settingKey) as? Bool ?? true
    }

    /// The device this app gave the Watch, kept until the host replaces it.
    @Published private(set) var stored: WatchLocalLiveDevice? {
        didSet { save() }
    }
    @Published private(set) var registrationInFlight = false
    /// Why the last registration failed, worded for Settings: nil while it
    /// is going well. The relay not knowing devices yet is the common one.
    @Published private(set) var lastFailure: String?
    /// When the last registration was tried, so a context shared on every
    /// little change doesn't ask the host each time.
    private var lastAttempt = Date.distantPast
    /// Don't ask the host more often than this while the app runs.
    static let attemptInterval = TimeInterval(5 * 60)

    private init() {
        // The blob carries the 32-byte device key: a bearer credential for a
        // public relay endpoint, so it lives in the keychain, not a plist.
        if let data = KeychainHelper.loadWatchLocalLiveDevice(),
           let device = try? JSONDecoder().decode(WatchLocalLiveDevice.self, from: data) {
            stored = device
            return
        }
        // One-time move off UserDefaults for installs that stored it there.
        guard let data = UserDefaults.standard.data(forKey: Self.storedDeviceKey),
              let device = try? JSONDecoder().decode(WatchLocalLiveDevice.self, from: data) else { return }
        stored = device
        // didSet doesn't fire in init, so write it by hand before clearing.
        // Only drop the UserDefaults copy once the keychain has it: deleting
        // first would lose the registration if the write failed.
        if let encoded = try? JSONEncoder().encode(device),
           KeychainHelper.saveWatchLocalLiveDevice(encoded) {
            UserDefaults.standard.removeObject(forKey: Self.storedDeviceKey)
        }
    }

    /// The device for the Watch's application context: nil when the
    /// feature is off or the stored device is about to expire (a refresh is
    /// on its way, or the host is unreachable and this one dies on its own).
    var contextDevice: WatchLocalLiveDevice? {
        guard Self.enabled, let stored, stored.usable() else { return nil }
        return stored
    }

    /// Whether the stored device still has room: false asks for a refresh.
    var needsRefresh: Bool {
        guard Self.enabled else { return false }
        guard let stored, let expiresAt = stored.expiresAt else { return stored == nil }
        return expiresAt.timeIntervalSinceNow < WatchLocalLiveDeviceClient.renewMargin
    }

    /// TTL plus drift: the stored device was minted for another dashboard,
    /// another hands-free profile, or older spoken phrases — so the Watch
    /// would dial the wrong host or keep greeting with stale words.
    func needsRefresh(profile: String?, dashboardID: String?,
                      greeting: String? = nil, endPhrases: [String]? = nil,
                      agentInstructions: String? = nil) -> Bool {
        guard Self.enabled else { return false }
        guard let stored else { return true }
        // Drift is its own reason: gating it on the TTL would let a device
        // minted on dashboard A keep getting shared for hours after the user
        // switched to B, simply because it still had most of its day left.
        if stored.profile != profile || stored.dashboardID != dashboardID { return true }
        if stored.greeting != greeting { return true }
        if stored.endPhrases != endPhrases { return true }
        if stored.agentInstructions != agentInstructions { return true }
        // Nothing changed: wait for the expiry.
        return needsRefresh
    }

    /// Fire and forget, for the paths that share the context: registers
    /// only when the stored device needs it.
    func refreshSoon(appState: AppState) {
        let preferences = appState.loadCallVoicePreferences(profile: appState.handsFreeProfile)
        guard needsRefresh(profile: appState.handsFreeProfile,
                           dashboardID: appState.activeDashboardID?.uuidString,
                           greeting: preferences.liveVoiceGreeting,
                           endPhrases: preferences.resolvedSpokenEndConversationPhrases,
                           agentInstructions: appState.localLiveAgentSetup()?.instructions),
              Date().timeIntervalSince(lastAttempt) > Self.attemptInterval else { return }
        Task { await refresh(appState: appState) }
    }

    /// Registers the device when the app can serve one, sharing the fresh
    /// one with the Watch. Skips quietly when Local Live isn't ready, the
    /// feature is off, or a registration is already under way.
    func refresh(appState: AppState) async {
        guard Self.enabled, !registrationInFlight else { return }
        registrationInFlight = true
        lastAttempt = Date()
        defer { registrationInFlight = false }
        let profile = appState.handsFreeProfile
        guard let plan = try? await appState.prepareWatchLocalLiveCall(profile: profile) else {
            lastFailure = AppLocalization.string("Local Live isn't ready on this host yet.", table: .watchCarPlay)
            return
        }
        let registration = WatchLocalLiveDeviceClient.Registration(
            profile: plan.connection.profile,
            tools: [WatchToolAnswer.webSearch],
            maxJobs: nil,
            jobOptions: [:],
            jobProfiles: [],
            greeting: plan.greeting,
            endPhrases: plan.endPhrases,
            voiceApprovals: WatchJobSettings.voiceApprovals
        )
        let client = WatchLocalLiveDeviceClient.activeDashboard()
        // Fixed before the await: switching dashboards mid-registration would
        // otherwise stamp this device with the new dashboard's id while the
        // host that answered is the old one, and pending POST writes survive
        // bridge invalidation.
        let dashboardID = appState.activeDashboardID?.uuidString
        // Read once: a second read after the await would store what the user
        // switched to rather than what the request actually carried.
        let agentSetup = appState.localLiveAgentSetup()
        // The same id while the device lives: a fresh one each refresh would
        // leave the host holding a device per day against maxDevices.
        let previousID = stored?.deviceID
        do {
            var device = try await client.register(registration, deviceID: previousID,
                                                   agent: agentSetup)
            // The user may have disabled the feature while it was in flight.
            // Storing it would resurface a device just switched off, so it
            // goes back to the host that made it instead of lingering live.
            guard Self.enabled else {
                Task { try? await client.revoke(deviceID: device.deviceID, profile: profile) }
                return
            }
            device.profile = profile
            device.dashboardID = dashboardID
            device.greeting = plan.greeting
            device.endPhrases = plan.endPhrases
            device.agentInstructions = agentSetup?.instructions
            stored = device
            lastFailure = nil
            // A successful write is also migration's chance to finish: the
            // UserDefaults copy would otherwise sit until the next boot that
            // happens to take the migration path.
            UserDefaults.standard.removeObject(forKey: Self.storedDeviceKey)
        } catch {
            lastFailure = AppLocalization.string("Hermes couldn't register your Watch. Update its Conduit plugin.", table: .watchCarPlay)
            return
        }
        appState.shareWatchCallVoices()
    }

    /// Called when the user turns the feature off: the Watch drops its
    /// device at once and the host retires it.
    func disable(appState: AppState) async {
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: Self.settingKey)
        if let device = stored {
            await WatchLocalLiveDeviceClient.activeDashboard().revoke(deviceID: device.deviceID, profile: appState.handsFreeProfile)
        }
        stored = nil
        appState.shareWatchCallVoices()
    }

    func enable(appState: AppState) async {
        UserDefaults.standard.set(true, forKey: Self.settingKey)
        await refresh(appState: appState)
    }

    private func save() {
        if let stored, let data = try? JSONEncoder().encode(stored) {
            KeychainHelper.saveWatchLocalLiveDevice(data)
        } else {
            KeychainHelper.clearWatchLocalLiveDevice()
        }
    }
}
