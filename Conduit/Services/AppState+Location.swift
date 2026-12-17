//
//  AppState+Location.swift
//  Conduit
//
//  Location sharing's connection to Hermes. Batches go to the dashboard and
//  profile sharing is bound to, over that dashboard's own connection when
//  it's the one in use, else with the host pass (LocationHostClient): a
//  background wake may come before Conduit reconnects, and the Location
//  Push extension never has the connection. The pass is refreshed here
//  whenever the bound dashboard is connected. Never through the push relay.
//

import Foundation
import UIKit
import WebKit

extension AppState {
    /// Settings shows Location once the host's plugin serves it, or while
    /// sharing is on (so it can be turned off when the plugin went away).
    var showsLocationSettings: Bool {
        notifierPlugin.reports(LocationSharingController.capability) || LocationSharingController.shared.settings.isOn
    }

    /// The binding for the dashboard and profile in use, for turning on.
    var locationDestination: LocationBinding? {
        guard let dashboardID = activeDashboardID, let baseURL = connection?.baseUrl else { return nil }
        return LocationBinding(dashboardID: dashboardID, profile: activeProfile, host: URL(string: baseURL)?.host ?? baseURL)
    }

    /// Wires location sharing to this app's connections. Once, at launch.
    func activateLocationSharing() {
        let controller = LocationSharingController.shared
        // At launch and on each foreground, before any send or monitor: a
        // dashboard removed before the sweep existed, or while the location
        // config couldn't be read, is found here rather than at the next
        // connect, the last one removed included (no connect follows it).
        // Only from the stored list itself: before the first unlock the
        // Keychain gives nothing, which isn't a removal, while removing the
        // last dashboard stores an empty list.
        if let stored = SavedDashboardRegistryStore.load() {
            endSharingWithRemovedDashboards(saved: Set(stored.dashboards.map(\.id)))
        }
        guard controller.requestProvider == nil else { return }
        controller.requestProvider = { [weak self] binding in
            await self?.locationRequest(for: binding)
        }
        controller.backgroundSignal = { [weak self] in
            Task { await self?.sendFocusIfChanged() }
        }
        // A native sign-in's refresh rotates its access token, and the host
        // pass carries a copy: saved again at once, or the push extension
        // goes on sending the old token until the next connect (issue 2028).
        // Registered once, behind the request provider's guard, and kept for
        // the app's life (one AppState).
        _ = NotificationCenter.default.addObserver(
            forName: .nativeOAuthTokensRotated, object: nil, queue: .main
        ) { [weak self] note in
            guard let dashboardID = note.userInfo?["dashboardID"] as? UUID else { return }
            Task { @MainActor in
                await self?.locationHostTokensRotated(dashboardID: dashboardID)
                // The Pulse, Plan limits and Inbox widgets' passes carry the same token.
                if self?.activeDashboardID == dashboardID {
                    await self?.savePulseWidgetAccess()
                    await self?.saveUsageWidgetAccess()
                    await self?.saveInboxWidgetAccess()
                }
            }
        }
        controller.activateAtLaunch()
    }

    /// The bound dashboard's connection, or the host pass for it.
    func locationRequest(for binding: LocationBinding) async -> LocationSyncEngine.Request? {
        // A background launch connects on its own; give it a moment.
        if activeDashboardID == binding.dashboardID, dashboardTicketBridge == nil {
            for _ in 0..<6 where dashboardTicketBridge == nil {
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        if activeDashboardID == binding.dashboardID, let bridge = dashboardTicketBridge {
            return { [weak self] path, method, body in
                // A dashboard swapped mid-send isn't where location goes.
                guard let self, bridge === self.dashboardTicketBridge, self.activeDashboardID == binding.dashboardID else {
                    throw DashboardTicketBridgeError.notReady
                }
                return try await bridge.requestJSON(
                    path: DashboardPath.withProfile(path, profile: binding.profile),
                    method: method, body: body, timeoutMilliseconds: 15_000
                )
            }
        }
        // Another combined dashboard kept connected beside the one on
        // screen: through its own connection, no switch and no host pass.
        if activeDashboardID != binding.dashboardID, let bridge = contextUploadBridge(for: binding.dashboardID) {
            return { [weak self] path, method, body in
                guard let self, bridge === self.contextUploadBridge(for: binding.dashboardID) else {
                    throw DashboardTicketBridgeError.notReady
                }
                return try await bridge.requestJSON(
                    path: DashboardPath.withProfile(path, profile: binding.profile),
                    method: method, body: body, timeoutMilliseconds: 15_000
                )
            }
        }
        guard let pass = LocationKeychain.loadHostPass(), pass.dashboardID == binding.dashboardID else { return nil }
        return { path, method, body in
            // Forgotten since (the dashboard was removed): nothing goes there.
            guard LocationKeychain.loadHostPass()?.dashboardID == binding.dashboardID else {
                throw DashboardTicketBridgeError.notReady
            }
            do {
                return try await LocationHostClient.requestJSON(
                    pass: pass, path: LocationHostClient.withProfile(path, profile: binding.profile),
                    method: method, body: body
                )
            } catch let error as LocationHostError {
                switch error {
                case .noPass: throw DashboardTicketBridgeError.notReady
                case .signInRequired: throw DashboardTicketBridgeError.signInRequired
                case .http(let status, let detail): throw DashboardTicketBridgeError.http(status: status, detail: detail)
                }
            } catch let error as URLError {
                throw DashboardTicketBridgeError.http(status: 0, detail: error.localizedDescription)
            }
        }
    }

    /// Connected to a dashboard: if it's the one location is bound to, keep
    /// the host pass current and send what's waiting.
    func locationHostConnected() async {
        let controller = LocationSharingController.shared
        // Bound, on or not: turning sharing off or pausing it must still
        // reach the host, and that may need the pass. Once background sharing
        // is off and flushed to the host, clear the pass and stop refreshing it.
        guard let binding = controller.binding,
              activeDashboardID == binding.dashboardID, dashboardTicketBridge != nil else { return }
        if controller.needsHostPass {
            await saveLocationHostPass(dashboardID: binding.dashboardID)
        } else if LocationKeychain.loadHostPass()?.dashboardID == binding.dashboardID {
            LocationKeychain.clearHostPass()
        }
        controller.hostConnected()
    }

    /// A native sign-in rotated its tokens: the pass is built again for the
    /// dashboard in use, or, for another dashboard sharing is bound to, its
    /// bearer token is swapped for the rotated one (the rest of the pass,
    /// address and proxy headers, didn't change).
    func locationHostTokensRotated(dashboardID: UUID) async {
        guard LocationSharingController.shared.binding?.dashboardID == dashboardID,
              LocationSharingController.shared.needsHostPass else { return }
        if activeDashboardID == dashboardID, dashboardTicketBridge != nil {
            await saveLocationHostPass(dashboardID: dashboardID)
            return
        }
        guard var pass = LocationKeychain.loadHostPass(), pass.dashboardID == dashboardID,
              // A native sign-in's pass: its bearer token and no cookies. A
              // cookie pass may carry a proxy's own Authorization header,
              // which is left alone.
              // A session token never rotates, so its pass is left too.
              pass.headers["Cookie"] == nil, pass.headers["Authorization"]?.hasPrefix("Bearer ") == true,
              let tokens = KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), !tokens.accessToken.isEmpty,
              !tokens.isSessionToken
        else { return }
        pass.headers["Authorization"] = "Bearer \(tokens.accessToken)"
        pass.expiresAt = tokens.expiresAt > 0 ? Date(timeIntervalSince1970: tokens.expiresAt) : nil
        pass.savedAt = Date()
        if !LocationKeychain.saveHostPass(pass) {
            LocationSyncEngine.log.error("Couldn't store the location host pass; background sends use the previous one")
        }
    }

    /// Sign Out of a dashboard ends the host pass made from its sign-in
    /// too (issue 2482): a session token's pass has no expiry and nothing
    /// to revoke on the host, so it would keep background sends signed in.
    /// Sharing stays bound, and the next sign-in's connect saves a new one.
    /// What wasn't sent yet goes too: it would go under the next sign-in.
    func forgetLocationHostPass(dashboardID: UUID) {
        // Only a save for this dashboard is stood down: the pass is saved
        // only for the dashboard sharing is bound to.
        if LocationSharingController.shared.binding?.dashboardID == dashboardID {
            locationHostPassGeneration &+= 1
        }
        LocationSharingController.shared.dropUnsent(boundTo: dashboardID)
        guard LocationKeychain.loadHostPass()?.dashboardID == dashboardID else { return }
        LocationKeychain.clearHostPass()
    }

    /// Saves the host pass for the dashboard in use, when location sharing
    /// is bound to it: at each connect, and when a native sign-in rotates
    /// its tokens.
    func saveLocationHostPass(dashboardID: UUID) async {
        let controller = LocationSharingController.shared
        guard controller.binding?.dashboardID == dashboardID,
              controller.needsHostPass,
              activeDashboardID == dashboardID, let bridge = dashboardTicketBridge else { return }
        let generation = locationHostPassGeneration
        if let pass = await dashboardHostPass(bridge: bridge, dashboardID: dashboardID),
           Self.keepsReadHostPass(
               pass,
               readAtGeneration: generation,
               generationNow: locationHostPassGeneration,
               boundDashboardID: controller.binding?.dashboardID
           ),
           !LocationKeychain.saveHostPass(pass) {
            // Logged by LocationKeychain. The previous pass (if any) stays;
            // the app still sends through the dashboard connection, but the
            // extension and background sends may be signed out until the
            // next connect saves it.
            LocationSyncEngine.log.error("Couldn't store the location host pass; background sends use the previous one")
        }
    }

    /// Whether a host pass read during a connect is kept: not when the
    /// dashboard was signed out (the generation moved on) or sharing was
    /// unbound or bound elsewhere while it was read.
    static func keepsReadHostPass(
        _ pass: LocationHostPass,
        readAtGeneration: Int,
        generationNow: Int,
        boundDashboardID: UUID?
    ) -> Bool {
        readAtGeneration == generationNow && boundDashboardID == pass.dashboardID
    }

    /// The headers this dashboard's requests carry, for sending without the
    /// app: a native sign-in's access token, else the session cookies, and
    /// the proxy headers. Location sharing's pass, and the Pulse widget's
    /// (AppState+PulseWidget).
    func dashboardHostPass(bridge: DashboardTicketBridge, dashboardID: UUID) async -> LocationHostPass? {
        let path = "\(LocationHostClient.base)/ingest"
        // The dashboard page's fetch resolves an absolute path against its
        // origin, so the pass keeps the origin.
        guard let url = DashboardTicketBridge.pageRequestURL(path: path, baseURL: bridge.baseURL),
              let scheme = url.scheme, let host = url.host else { return nil }
        var origin = "\(scheme)://\(host)\(url.port.map { ":\($0)" } ?? "")"
        // A native sign-in's requests go under the base URL's path instead.
        if bridge.usesNativeOAuth, let normalized = try? ConnectionURLPolicy.normalizedBaseURL(bridge.baseURL) {
            origin = normalized
        }
        let request = URLRequest(url: url).applyingProxyHeaders(cloudflare: bridge.cloudflareAccess)
        var headers = request.allHTTPHeaderFields ?? [:]
        var expiresAt: Date?
        if bridge.usesNativeOAuth {
            guard let tokens = KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), !tokens.accessToken.isEmpty else {
                return nil
            }
            // A session token goes in Hermes' own header, beside a proxy's
            // Authorization extra header.
            let header = tokens.requestHeader
            headers[header.name] = header.value
            if tokens.expiresAt > 0, !tokens.isSessionToken { expiresAt = Date(timeIntervalSince1970: tokens.expiresAt) }
        } else {
            var cookies = DashboardCookiePersistence.mirroredCookies(dashboardID: dashboardID)
            if PhoneScenePresence.isInForeground, let live = await webKitCookies(bridge) { cookies += live }
            cookies += DashboardCookiePersistence.nativeCookieStorage(for: dashboardID).cookies ?? []
            cookies += bridge.backgroundIssuedCookies
            let fresh = DashboardTicketBridge.freshestCookies(cookies)
            let cookieHeader = NativeAuthCookiePolicy.headerFields(for: fresh, url: url)
            guard !cookieHeader.isEmpty else { return nil }
            // A cookie's own expiry says little (a session cookie has
            // none): the host's answer decides whether the pass still works.
            headers.merge(cookieHeader) { _, new in new }
        }
        return LocationHostPass(dashboardID: dashboardID, baseURL: origin, headers: headers,
                                expiresAt: expiresAt, savedAt: Date())
    }

    /// WebKit's cookies for the dashboard, or nil if it doesn't answer soon.
    private func webKitCookies(_ bridge: DashboardTicketBridge) async -> [HTTPCookie]? {
        let store = bridge.webView.configuration.websiteDataStore.httpCookieStore
        return await withCheckedContinuation { (continuation: CheckedContinuation<[HTTPCookie]?, Never>) in
            let once = LocationOnce()
            store.getAllCookies { cookies in
                Task { @MainActor in once.run { continuation.resume(returning: cookies) } }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                once.run { continuation.resume(returning: nil) }
            }
        }
    }

    /// The saved places "Don't call me while I'm at" offers: the ones sent
    /// to this dashboard and profile, so the host knows their ids.
    var locationPlacesForCalls: [LocationSavedPlace] {
        let controller = LocationSharingController.shared
        guard let binding = controller.binding, binding.dashboardID == activeDashboardID,
              binding.profile == activeProfile else { return [] }
        return controller.places
    }

    // MARK: Voice calls

    /// Whether the user is talking to Hermes by voice: a live call, the
    /// classic Voice sheet, or CarPlay voice.
    var isTalkingToHermesByVoice: Bool {
        isLiveVoiceCallActive || showVoiceSheet || isCarPlayVoiceSurfaceActive
    }

    /// A voice call began: location shares a fix now and when the phone moves.
    func noteVoiceCallStartedForLocation() {
        LocationSharingController.shared.voiceCallStarted { [weak self] in
            self?.isTalkingToHermesByVoice ?? false
        }
    }
}
