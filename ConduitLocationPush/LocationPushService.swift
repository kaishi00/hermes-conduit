import CoreLocation
import Foundation
import os

/// Answers the agent's on-demand locate (designs/location-awareness.md
/// section 12, contract section 5) while Conduit may not be running.
///
/// The relay sends a `location` push for a `locate` the agent asked for.
/// This extension checks it the way the Notification Service Extension
/// checks a notification, answers only for the dashboard and profile
/// location sharing is bound to while background sharing is on and not
/// paused, takes one fix at the background precision (or the best the phone
/// has when none that sharp comes in time), seals it with the
/// key the app agreed with the host, and posts it straight to the host with
/// the app's host pass (LocationHostClient). The relay never sees where the
/// phone is. Anything that doesn't check out posts nothing.
///
/// The same push can carry a maps request instead (designs/maps-v1-contract.md):
/// the request is fetched sealed from the host, answered with MapKit on this
/// iPhone (MapsEngine), and the sealed answer posted back.
final class LocationPushService: NSObject, CLLocationPushServiceExtension, CLLocationManagerDelegate {
    // didReceive and serviceExtensionWillTerminate may run on different
    // threads; the lock guards `completion` and `work`, so completion runs
    // exactly once and the task is cancelled whichever comes first.
    private let lock = NSLock()
    private var completion: (() -> Void)?
    @MainActor private var manager: CLLocationManager?
    /// Beside `manager` at Precise: the same request at a rougher accuracy,
    /// which iOS answers sooner. Its fix is used only when `manager`'s
    /// doesn't come.
    @MainActor private var roughManager: CLLocationManager?
    @MainActor private var roughFix: CLLocation?
    @MainActor private var fixRequests = LocationFixRequests(withRough: false)
    @MainActor private var serviceSession: AnyObject?
    @MainActor private var fixWait: LocationFixWait<CLLocation>?
    private var work: Task<Void, Never>?
    /// The locate claimed in the replay store and not answered yet:
    /// released if the extension finishes or is stopped without posting.
    /// If iOS kills the extension outright the claim ages out instead.
    private var pendingReplayKey: String?
    /// The replay namespace of `pendingReplayKey`: "locate" or "maps".
    private var pendingNamespace = "locate"
    private static let claimLifetime: TimeInterval = 30
    /// Why a request went unanswered, for a device log: the host only sees a
    /// timeout (issue 2028). Ids and reasons only, never a position.
    private static let log = Logger(subsystem: "com.milim.relay", category: "location-push")

    // The whole answer has to fit iOS's budget for this extension.
    private static let fixTimeout: TimeInterval = 6
    private static let geocodeTimeout: TimeInterval = 1.5
    private static let postTimeout: TimeInterval = 8
    // A maps request (designs/maps-v1-contract.md): the host waits 20 s
    // in all, so fetch (4), fix (6), lookup (5) and answer (5) fit in it.
    private static let mapsFetchTimeout: TimeInterval = 4
    private static let mapsLookupDeadline: TimeInterval = 5
    private static let mapsPostTimeout: TimeInterval = 5

    func didReceiveLocationPushPayload(_ payload: [String: Any], completion: @escaping () -> Void) {
        lock.withLock { self.completion = completion }
        var userInfo: [AnyHashable: Any] = [:]
        for (key, value) in payload { userInfo[AnyHashable(key)] = value }
        let task = Task { [weak self] in
            await self?.answer(userInfo)
            self?.finish()
        }
        // Installed only while the push is still open: if iOS stopped the
        // extension in between, finish already ran and the task just stops.
        let installed: Bool = lock.withLock {
            guard self.completion != nil else { return false }
            work = task
            return true
        }
        if !installed { task.cancel() }
    }

    func serviceExtensionWillTerminate() {
        let task: Task<Void, Never>? = lock.withLock {
            defer { work = nil }
            return work
        }
        task?.cancel()
        finish()
    }

    /// Ends the push: releases an unanswered replay key, tears down location
    /// hardware on the main thread, and invokes completion only afterward.
    private func finish() {
        let (handler, unanswered, namespace): ((() -> Void)?, String?, String) = lock.withLock {
            defer {
                completion = nil
                work = nil
                pendingReplayKey = nil
            }
            return (completion, pendingReplayKey, pendingNamespace)
        }
        if let unanswered { E2ESeenStore.shared.remove(unanswered, namespace: namespace) }
        let complete = {
            MainActor.assumeIsolated {
                self.teardownLocation()
            }
            handler?()
        }
        if Thread.isMainThread {
            complete()
        } else {
            DispatchQueue.main.async(execute: complete)
        }
    }

    private func answer(_ payload: [AnyHashable: Any]) async {
        guard let request = LocationLocateRequest.parse(
            payload,
            records: KeychainE2EKeyStore().records(),
            knownGatewayIDs: NotificationSharedSettings.knownGatewayIDs,
            keysProvisioned: NotificationSharedSettings.keysProvisioned
        ) else {
            // No id to name: the envelope didn't open for this iPhone.
            Self.log.error("location push not answered: it didn't verify for this iPhone (untrusted, no key, or no locate or maps id)")
            return
        }
        if request.kind == .maps {
            await answerMaps(request)
            return
        }
        let id = request.id
        guard case .value(let config) = LocationSharedStore.readConfig(),
              request.isAnswered(by: config, at: Date()),
              let binding = config.binding
        else { return Self.unanswered(id, "not answered by sharing's binding, consent or pause, or its config unreadable", kind: "locate") }
        guard let key = LocationKeychain.loadKey(), key.deviceID == config.deviceID else {
            return Self.unanswered(id, "no location key for this device", kind: "locate")
        }
        guard let pass = LocationKeychain.loadHostPass(), pass.dashboardID == binding.dashboardID else {
            return Self.unanswered(id, "no host pass for the bound dashboard", kind: "locate")
        }
        guard pass.isUsable(at: Date()) else {
            return Self.unanswered(id, "the host pass's sign-in has expired", kind: "locate")
        }
        // A second delivery of the same request is answered once. The key
        // is claimed now (a concurrent delivery stops here), marked answered
        // after the post, and released if the answer doesn't reach the
        // host; a claim left by a killed extension ages out after
        // `claimLifetime`. Either way a redelivery can try again.
        // Stopped already (iOS's time ran out): leave it to a redelivery.
        guard !Task.isCancelled else { return Self.unanswered(id, "stopped by iOS", kind: "locate") }
        guard E2ESeenStore.shared.claim(request.replayKey, namespace: "locate", ttl: Self.claimLifetime) else {
            return Self.unanswered(id, "already claimed or answered (a redelivery)", kind: "locate")
        }
        lock.withLock {
            pendingReplayKey = request.replayKey
            pendingNamespace = "locate"
        }

        let precision = config.settings.backgroundPrecision
        // Stopped between the claim and here: don't arm location hardware.
        guard !Task.isCancelled else { return Self.unanswered(id, "stopped by iOS", kind: "locate") }
        let (location, approximate) = await fix(precision: precision)
        guard !Task.isCancelled else { return Self.unanswered(id, "stopped by iOS", kind: "locate") }
        guard let location else { return Self.unanswered(id, "no fix (Core Location failed, or none within \(Int(Self.fixTimeout)) s, and none from the last \(Int(LocationFixFallback.maxAge)) s)", kind: "locate") }
        // The area is a nicety: sent only if the geocoder answers quickly.
        var area: LocationArea?
        if precision != .places, !Task.isCancelled { area = await Self.area(for: location, timeout: Self.geocodeTimeout) }

        // Paused, turned off or its detail lowered while the fix was on its
        // way: nothing goes.
        guard let now = Self.answeringConfig(request, detail: precision) else {
            return Self.unanswered(id, "sharing no longer answers it after the fix (paused, off, detail lowered, bound elsewhere, or its config unreadable)", kind: "locate")
        }
        // The batch is sharing as it is now, which still answers: a voice
        // mode turned off during the fix wait never goes back to the host.
        var batch = LocationBatch(sentAt: Date(), settings: now.settings)
        batch.approximateOnly = approximate || now.approximateOnly
        batch.knownPlaces = now.places
        // The same place list the app sends, so the host's stays current.
        // (No coordinates: names, kinds and ids only.)
        batch.places = now.places
        batch.fix = LocationFixRecord(source: .locate, raw: LocationRawFix(location), area: area)
        batch.locateID = request.id
        batch.voiceReaders = now.voiceReaders ?? []
        guard let body = try? LocationIngest.body(batch, key: key) else {
            return Self.unanswered(id, "the batch couldn't be sealed", kind: "locate")
        }
        guard !Task.isCancelled else { return Self.unanswered(id, "stopped by iOS", kind: "locate") }
        do {
            _ = try await LocationHostClient.requestJSON(
                pass: pass,
                path: LocationHostClient.withProfile("\(LocationHostClient.base)/ingest", profile: binding.profile),
                method: "POST",
                body: body,
                timeout: Self.postTimeout
            )
            // Answered: a redelivery of this locate stays a replay.
            lock.withLock { pendingReplayKey = nil }
            E2ESeenStore.shared.markAnswered(request.replayKey, namespace: "locate")
        } catch {
            // The claim is released (finish), so a redelivery can answer;
            // this fix isn't kept, and the app shares its own next time.
            Self.unanswered(request.id, "post failed: \(Self.describe(error))", via: pass, kind: "locate")
        }
    }

    // MARK: Maps

    /// Answers a maps request (designs/maps-v1-contract.md sections 2-4):
    /// fetches it sealed from the host, runs it with MapKit, and posts the
    /// sealed answer. Only for the dashboard and profile sharing is bound
    /// to; while sharing is paused or the background layer is off, the
    /// answer is "paused". A fix is taken only when the request uses "me".
    private func answerMaps(_ request: LocationLocateRequest) async {
        let id = request.id
        guard case .value(let config) = LocationSharedStore.readConfig(),
              request.isForBinding(of: config),
              config.settings.background,
              let binding = config.binding
        else { return Self.unanswered(id, "not for the dashboard and profile sharing is bound to, background sharing is off, or its config unreadable") }
        guard let key = LocationKeychain.loadKey(), key.deviceID == config.deviceID, key.answersMaps,
              let deviceQuery = Self.queryValue(key.deviceID), let kidQuery = Self.queryValue(key.kid)
        else { return Self.unanswered(id, "no location key that answers maps") }
        guard let pass = LocationKeychain.loadHostPass(), pass.dashboardID == binding.dashboardID else {
            return Self.unanswered(id, "no host pass for the bound dashboard")
        }
        guard pass.isUsable(at: Date()) else { return Self.unanswered(id, "the host pass's sign-in has expired") }
        guard LocationLocateRequest.isMapsID(id) else { return Self.unanswered(id, "not a maps request id") }
        guard !Task.isCancelled else { return Self.unanswered(id, "stopped by iOS") }
        guard E2ESeenStore.shared.claim(request.replayKey, namespace: "maps", ttl: Self.claimLifetime) else {
            return Self.unanswered(id, "already claimed or answered (a redelivery)")
        }
        lock.withLock {
            pendingReplayKey = request.replayKey
            pendingNamespace = "maps"
        }

        let path = "\(LocationHostClient.base)/maps/\(request.id)"
        let sealed: [String: Any]
        do {
            sealed = try await LocationHostClient.requestJSON(
                pass: pass,
                path: LocationHostClient.withProfile("\(path)?device_id=\(deviceQuery)&kid=\(kidQuery)", profile: binding.profile),
                method: "GET",
                body: nil,
                timeout: Self.mapsFetchTimeout
            )
        } catch {
            // Expired, answered, another device's, or the host is away:
            // nothing to answer. The claim is released (finish).
            return Self.unanswered(id, "fetch failed: \(Self.describe(error))", via: pass)
        }
        guard !Task.isCancelled else { return Self.unanswered(id, "stopped by iOS") }
        guard let body = try? LocationCrypto.openMapsRequest(sealed, key: key, id: request.id),
              body["id"] as? String == request.id
        else { return Self.unanswered(id, "the request didn't open with this iPhone's key") }

        let answer: MapsAnswer
        switch MapsRequest.parse(body) {
        case .failure(let failure):
            answer = .failure(failure)
        case .success(let maps):
            // Too late: the host refuses answers after expires_at, so none is sent.
            if let expiresAt = maps.expiresAt, expiresAt < Date() { return Self.unanswered(id, "expired before it was answered") }
            let found = await run(maps, config: config)
            // Paused or turned off while the fix or the lookup was on its
            // way: the host hears "paused", not what was found.
            answer = Self.stillAnswers(request, detail: config.settings.backgroundPrecision) ? found : .failure(.paused)
        }
        guard !Task.isCancelled else { return Self.unanswered(id, "stopped by iOS") }
        guard let envelope = try? LocationCrypto.mapsAnswer(plaintext: answer.plaintext(id: request.id), key: key, id: request.id)
        else { return Self.unanswered(id, "the answer couldn't be sealed") }
        do {
            _ = try await LocationHostClient.requestJSON(
                pass: pass,
                path: LocationHostClient.withProfile(path, profile: binding.profile),
                method: "POST",
                body: envelope,
                timeout: Self.mapsPostTimeout
            )
            lock.withLock { pendingReplayKey = nil }
            E2ESeenStore.shared.markAnswered(request.replayKey, namespace: "maps")
        } catch {
            // The claim is released (finish), so a redelivery can answer.
            Self.unanswered(id, "answer failed: \(Self.describe(error))", via: pass)
        }
    }

    // MARK: Diagnostics

    /// With `via`, the address the request went to: its scheme in the open
    /// (http or https is what tells an ATS refusal from the rest), its host
    /// private. Never the pass's headers.
    private static func unanswered(_ id: String, _ reason: String, via pass: LocationHostPass? = nil, kind: String = "maps") {
        guard let pass else {
            log.error("\(kind, privacy: .public) request \(id, privacy: .public) not answered: \(reason, privacy: .public)")
            return
        }
        let url = URL(string: pass.baseURL)
        let scheme = url?.scheme ?? "?"
        let host = "\(url?.host ?? "?")\(url?.port.map { ":\($0)" } ?? "")"
        log.error("\(kind, privacy: .public) request \(id, privacy: .public) not answered: \(reason, privacy: .public) (\(scheme, privacy: .public)://\(host, privacy: .private))")
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case let error as URLError: return "URLError \(error.code.rawValue)"
        case LocationHostError.noPass: return "address outside the pass"
        case LocationHostError.signInRequired: return "sign-in required (the pass expired, or a redirect, 401 or 403)"
        case LocationHostError.http(let status, _): return "HTTP \(status)"
        default: return String(describing: type(of: error))
        }
    }

    /// The answer, with "me" at the background precision (and the host's
    /// `detail`, whichever is stricter).
    private func run(_ request: MapsRequest, config: LocationSharedConfig) async -> MapsAnswer {
        let now = Date()
        guard config.settings.shares(.locate, at: now) else { return .failure(.paused) }
        var me: MapsMe?
        if request.usesMe {
            var precision = config.settings.backgroundPrecision
            if config.approximateOnly { precision = precision.capped(at: .area) }
            if precision == .places {
                me = .unavailable(.noLocation("Location detail is Places only, so nothing can be worked out from where the user is."))
            } else {
                guard !Task.isCancelled else { return .failure(.timeout) }
                let (location, approximate) = await fix(precision: precision)
                if let location {
                    let detail = LocationFixFallback.mapsDetail(precision, at: location)
                    me = .at(location, approximate ? detail.capped(at: .area) : detail)
                } else {
                    me = .unavailable(.noLocation())
                }
            }
        }
        guard !Task.isCancelled else { return .failure(.timeout) }
        let context = MapsContext(me: me, places: config.places, now: now)
        return await MapsEngine.answer(request, context: context, deadline: Self.mapsLookupDeadline)
    }

    /// Whether sharing still answers `request` at `detail`, read again from
    /// the config the app writes when the user pauses, turns it off or
    /// lowers its detail: checked after the waits, not only before them
    /// (issue 1881).
    private static func stillAnswers(_ request: LocationLocateRequest, detail: LocationPrecision) -> Bool {
        answeringConfig(request, detail: detail) != nil
    }

    /// The config as it is now, when it still answers `request` at `detail`.
    private static func answeringConfig(_ request: LocationLocateRequest, detail: LocationPrecision) -> LocationSharedConfig? {
        guard case .value(let config) = LocationSharedStore.readConfig() else { return nil }
        return request.isAnswered(by: config, at: Date()) && config.settings.backgroundPrecision.capped(at: detail) == detail
            ? config : nil
    }

    /// A value for the query string: ids are `[A-Za-z0-9_-]` already.
    private static func queryValue(_ value: String) -> String? {
        value.range(of: "^[A-Za-z0-9_-]{1,80}$", options: .regularExpression) != nil ? value : nil
    }

    // MARK: One fix

    /// One fix at about `precision`'s accuracy; when none comes in time, a
    /// rougher one, else the last position iOS had if it's recent. Its
    /// accuracy and time go with the answer.
    @MainActor
    private func fix(precision: LocationPrecision) async -> (CLLocation?, Bool) {
        guard !Task.isCancelled else { return (nil, false) }
        let manager = CLLocationManager()
        // iOS 18 lets an extension use location only inside a
        // session for the authorization the app holds.
        self.serviceSession = CLServiceSession(authorization: .always)
        manager.delegate = self
        manager.desiredAccuracy = precision == .precise ? kCLLocationAccuracyNearestTenMeters : kCLLocationAccuracyHundredMeters
        self.manager = manager
        let approximate = manager.accuracyAuthorization == .reducedAccuracy
        if precision == .precise, !approximate {
            let rough = CLLocationManager()
            rough.delegate = self
            rough.desiredAccuracy = kCLLocationAccuracyHundredMeters
            roughManager = rough
        }
        fixRequests = LocationFixRequests(withRough: roughManager != nil)

        let wait = LocationFixWait<CLLocation>()
        self.fixWait = wait
        let location = await wait.wait(
            timeout: Self.fixTimeout,
            start: {
                manager.requestLocation()
                self.roughManager?.requestLocation()
            },
            atTimeout: { self.fallbackFix() },
            teardown: { self.teardownLocation() }
        )
        return (location, approximate)
    }

    @MainActor
    private func teardownLocation() {
        resumeFix(nil)
        fixWait = nil
        manager?.delegate = nil
        manager = nil
        roughManager?.delegate = nil
        roughManager = nil
        roughFix = nil
        serviceSession = nil
    }

    /// The rougher fix, else the last position iOS had when it's recent.
    @MainActor
    private func fallbackFix() -> CLLocation? {
        LocationFixFallback.recent(roughFix) ?? LocationFixFallback.recent(manager?.location)
    }

    @MainActor
    private func resumeFix(_ location: CLLocation?) {
        fixWait?.resolve(location)
    }

    /// The rough request answered, or either failed: with none left to wait
    /// for, the wait ends with what there is.
    @MainActor
    private func requestEnded(_ manager: CLLocationManager) {
        guard manager === self.manager || manager === roughManager else { return }
        if fixRequests.ended(rough: manager === roughManager) { resumeFix(fallbackFix()) }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let location = locations.last
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if manager === self.roughManager {
                    self.roughFix = location
                    self.requestEnded(manager)
                } else if manager === self.manager {
                    self.resumeFix(location)
                }
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.requestEnded(manager) }
        }
    }

    // MARK: Area

    /// Neighbourhood, city and country from Apple's geocoder, or nil when it
    /// doesn't answer within `timeout`.
    private static func area(for location: CLLocation, timeout: TimeInterval) async -> LocationArea? {
        let geocoder = CLGeocoder()
        let lock = NSLock()
        var done = false
        return await withCheckedContinuation { (continuation: CheckedContinuation<LocationArea?, Never>) in
            func resume(_ area: LocationArea?) {
                let first: Bool = lock.withLock {
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: area) }
            }
            geocoder.reverseGeocodeLocation(location) { placemarks, _ in
                resume(placemarks?.first.map { placemark in
                    LocationArea(
                        name: placemark.subLocality ?? placemark.locality,
                        locality: placemark.locality,
                        region: placemark.administrativeArea,
                        country: placemark.country,
                        countryCode: placemark.isoCountryCode
                    )
                })
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                geocoder.cancelGeocode()
                resume(nil)
            }
        }
    }
}
