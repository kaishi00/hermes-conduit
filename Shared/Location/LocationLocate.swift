//
//  LocationLocate.swift
//  Conduit
//
//  The agent's on-demand locate (designs/location-v1-contract.md section 5),
//  as the Location Push extension receives it. The relay sends a `location`
//  push shaped like a notification: for a pairing with an end-to-end key a
//  sealed `conduit_e2e` envelope (inner `profile` and `locate.id`) with the
//  routing stub `conduit {type: "location.requested", e2e: 1, gateway_id,
//  dashboard_id}`; for a keyless pairing the plain stub with `profile` and
//  `locate.id`. It's opened with the same keys and trust rules as the
//  Notification Service Extension, and answered only for the dashboard and
//  profile sharing is bound to, while background sharing is on and not
//  paused. The same push can instead carry a maps request id (`maps.id`,
//  sealed or in the plain stub like `locate`; designs/maps-v1-contract.md
//  section 2); the lookup itself is always fetched sealed from the host.
//

import CoreLocation
import Foundation

struct LocationLocateRequest: Equatable {
    static let type = "location.requested"

    /// What the push asks for: a fix (`locate`), or a maps lookup the
    /// phone answers with MapKit (`maps`, designs/maps-v1-contract.md
    /// section 2, end-to-end pairings only).
    enum Kind: String, Equatable {
        case locate, maps
    }

    var id: String
    var profile: String?
    var gatewayID: String?
    var dashboardID: UUID?
    /// Identifies the push across deliveries (replay checks).
    var replayKey: String
    var kind: Kind = .locate

    /// The request in a location push, or nil when it doesn't verify.
    static func parse(
        _ payload: [AnyHashable: Any],
        records: [E2EKeyRecord],
        knownGatewayIDs: Set<String>,
        keysProvisioned: Bool,
        now: Date = Date()
    ) -> LocationLocateRequest? {
        switch NotificationE2E.evaluate(
            payload, records: records, knownGatewayIDs: knownGatewayIDs, keysProvisioned: keysProvisioned, now: now
        ) {
        case .untrusted:
            return nil
        case .verified(let verified):
            guard verified.type == type else { return nil }
            // A locate wins over a maps id in the same push (the host never
            // sends both).
            let kind: Kind
            let id: String
            if let locate = locateID(verified.content["locate"]) {
                kind = .locate
                id = locate
            } else if let maps = mapsID(verified.content["maps"]) {
                kind = .maps
                id = maps
            } else {
                return nil
            }
            let profile = (verified.content["profile"] as? String) ?? verified.record.profile
            return LocationLocateRequest(
                id: id, profile: profile, gatewayID: verified.record.gatewayID,
                dashboardID: verified.record.dashboardID.flatMap(UUID.init(uuidString:)),
                replayKey: verified.envelope.replayKey, kind: kind
            )
        case .legacy:
            guard let stub = NotificationE2E.routingStub(payload),
                  (stub["type"] as? String) == type else { return nil }
            // A pairing without keys: the id in the plain stub, read the
            // same way. A maps lookup itself is always fetched sealed.
            let kind: Kind
            let id: String
            if let locate = locateID(stub["locate"]) {
                kind = .locate
                id = locate
            } else if let maps = mapsID(stub["maps"]) {
                kind = .maps
                id = maps
            } else {
                return nil
            }
            return LocationLocateRequest(
                id: id, profile: stub["profile"] as? String, gatewayID: stub["gateway_id"] as? String,
                dashboardID: (stub["dashboard_id"] as? String).flatMap(UUID.init(uuidString:)),
                replayKey: "plain:\(id)", kind: kind
            )
        }
    }

    private static func locateID(_ value: Any?) -> String? {
        guard let id = (value as? [String: Any])?["id"] as? String,
              id.range(of: "^[A-Za-z0-9_-]{4,80}$", options: .regularExpression) != nil else { return nil }
        return id
    }

    /// A maps request id: `^m_[A-Za-z0-9_-]{16,64}$`. It goes into a path,
    /// so nothing else is taken.
    static func mapsID(_ value: Any?) -> String? {
        guard let id = (value as? [String: Any])?["id"] as? String, isMapsID(id) else { return nil }
        return id
    }

    static func isMapsID(_ id: String) -> Bool {
        id.range(of: "^m_[A-Za-z0-9_-]{16,64}$", options: .regularExpression) != nil
    }

    /// Whether this phone answers: the request is for the bound dashboard
    /// and profile, and background sharing is on and not paused.
    func isAnswered(by config: LocationSharedConfig, at now: Date) -> Bool {
        isForBinding(of: config) && config.settings.shares(.locate, at: now)
    }

    /// Whether the request is for the dashboard and profile sharing is bound
    /// to, whatever sharing's state (a maps request then hears "paused").
    func isForBinding(of config: LocationSharedConfig) -> Bool {
        guard let binding = config.binding, let dashboardID, dashboardID == binding.dashboardID else { return false }
        return Self.normalizedProfile(profile) == Self.normalizedProfile(binding.profile)
    }

    static func normalizedProfile(_ profile: String?) -> String {
        let trimmed = profile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "default" : trimmed
    }
}

/// What to answer with when the fix that was asked for didn't come in time.
/// iOS holds a rougher fix back until its own, longer timeout, so the wait
/// alone would end with nothing while the phone knows roughly where it is
/// (issue 5303).
enum LocationFixFallback {
    /// How old the position iOS already had may be to answer a locate or a
    /// maps request. Its time goes with it, so the agent sees its age.
    static let maxAge: TimeInterval = 120
    /// Rougher than this, a position doesn't tell one street from the next.
    static let streetAccuracy: CLLocationAccuracy = 100

    /// `known`, when it's valid and no older than `maxAge`. One dated ahead
    /// of the clock (it was set back since) isn't known to be recent; a few
    /// seconds ahead is iOS's own rounding.
    static func recent(_ known: CLLocation?, maxAge: TimeInterval = LocationFixFallback.maxAge, now: Date = Date()) -> CLLocation? {
        guard let known, known.horizontalAccuracy >= 0 else { return nil }
        let age = now.timeIntervalSince(known.timestamp)
        return age >= -5 && age <= maxAge ? known : nil
    }

    /// `location` when it's sharp enough to put a saved place's pin on: its
    /// circle can be 100 m, so a rougher one would move it streets away.
    static func forPin(_ location: CLLocation?) -> CLLocation? {
        guard let location, location.horizontalAccuracy >= 0, location.horizontalAccuracy <= streetAccuracy else { return nil }
        return location
    }

    /// The detail a maps answer may work out from `location`: a rough one
    /// counts as an area, whose distances are rounded more and whose routes
    /// have no steps, as the answer doesn't say how rough it is.
    static func mapsDetail(_ precision: LocationPrecision, at location: CLLocation) -> LocationPrecision {
        location.horizontalAccuracy > streetAccuracy ? precision.capped(at: .area) : precision
    }
}

/// One fix's requests still out: the sharp one, and beside it at Precise a
/// rough one. The sharp fix ends the wait when it comes; a sharp request that
/// failed leaves it to the rough one, which may still be on its way.
struct LocationFixRequests {
    private(set) var sharpOut = true
    private(set) var roughOut: Bool

    init(withRough: Bool) { roughOut = withRough }

    /// A request ended without the sharp fix: true when none is left to wait for.
    mutating func ended(rough: Bool) -> Bool {
        if rough { roughOut = false } else { sharpOut = false }
        return !sharpOut && !roughOut
    }
}

/// Main-actor, cancellation-aware single-fix wait used by `LocationPushService`.
/// Guarantees the continuation resumes at most once (on value, timeout, or task
/// cancellation) and runs `teardown` on the main actor before returning.
/// A timeout ends with `atTimeout`'s value, read before the teardown.
@MainActor
final class LocationFixWait<Value> {
    private var continuation: CheckedContinuation<Value?, Never>?

    func resolve(_ value: Value?) {
        let pending = continuation
        continuation = nil
        pending?.resume(returning: value)
    }

    func wait(
        timeout: TimeInterval,
        start: @MainActor () -> Void,
        atTimeout: @escaping @MainActor () -> Value? = { nil },
        teardown: @MainActor () -> Void
    ) async -> Value? {
        guard !Task.isCancelled else {
            teardown()
            return nil
        }
        let timer = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.resolve(atTimeout()) }
        }
        defer {
            timer.cancel()
            resolve(nil)
            teardown()
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                self.continuation = continuation
                start()
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, timeout), execute: timer)
            }
        } onCancel: {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.resolve(nil) }
            }
        }
    }
}
