//
//  LocationFixProvider.swift
//  Conduit
//
//  One position when sharing needs one: a recent enough fix iOS already
//  has, else a single `requestLocation()`, never continuous updates. Also
//  asks for permission (When In Use for "while I'm talking to Hermes",
//  Always for "in the background") and turns a position into an area name
//  with Apple's geocoder, on the phone, so the host never calls one.
//

import CoreLocation
import Foundation
import UIKit

@MainActor
final class LocationFixProvider: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    /// One caller waiting for a fix, and what it asked for.
    private struct Waiting {
        let continuation: CheckedContinuation<CLLocation?, Never>
        let accuracy: CLLocationAccuracy
        let maxAge: TimeInterval
    }

    /// The manager is set to the finest accuracy among them, so a coarse
    /// request can't weaken a precise one.
    private var waiting: [UUID: Waiting] = [:]
    private var requestInFlight = false
    private var cachedArea: (location: CLLocation, area: LocationArea)?

    /// Called when the user changes what Conduit may do.
    var authorizationChanged: (() -> Void)?

    override init() {
        super.init()
        manager.delegate = self
    }

    var authorizationStatus: CLAuthorizationStatus { manager.authorizationStatus }
    var isApproximate: Bool { manager.accuracyAuthorization == .reducedAccuracy }
    var canLocate: Bool {
        manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways
    }

    // MARK: Fixes

    /// The last position iOS has, however old: nothing is asked of it.
    var lastKnownFix: CLLocation? { manager.location }

    /// A position at about `accuracy`, no older than `maxAge`. When none
    /// comes within `timeout`, or iOS fails to find one, a rougher one it has
    /// that is no older than `maxAge` (it holds that back until its own
    /// timeout, issue 5303), else nil. The accuracy says how rough it is: a
    /// caller that needs a sharp one checks it (LocationFixFallback.forPin).
    func currentFix(accuracy: CLLocationAccuracy, maxAge: TimeInterval = 60, timeout: Duration = .seconds(10)) async -> CLLocation? {
        guard canLocate else { return nil }
        if let known = LocationFixFallback.recent(manager.location, maxAge: maxAge),
           known.horizontalAccuracy <= Self.acceptableCachedAccuracy(for: accuracy) {
            return known
        }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            waiting[id] = Waiting(continuation: continuation, accuracy: accuracy, maxAge: maxAge)
            applyFinestWanted()
            if !requestInFlight {
                requestInFlight = true
                manager.requestLocation()
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                self?.giveUp(id)
            }
        }
    }

    /// How rough a fix iOS already has may be and still answer a request
    /// for `accuracy`: twice that for Precise (10 m asks get 20 m), and the
    /// usual Wi-Fi 65 m otherwise.
    nonisolated static func acceptableCachedAccuracy(for accuracy: CLLocationAccuracy) -> CLLocationAccuracy {
        min(max(accuracy, 65), 2 * accuracy)
    }

    private func applyFinestWanted() {
        guard let finest = waiting.values.map(\.accuracy).min(), finest != manager.desiredAccuracy else { return }
        manager.desiredAccuracy = finest
    }

    static func desiredAccuracy(for precision: LocationPrecision) -> CLLocationAccuracy {
        switch precision {
        case .precise: return kCLLocationAccuracyNearestTenMeters
        // Places need to tell neighbouring places apart.
        case .places: return kCLLocationAccuracyHundredMeters
        case .area: return kCLLocationAccuracyHundredMeters
        }
    }

    /// One request gave up (its timeout). The rest keep the finest accuracy
    /// they need; with none left, the next request starts a new one.
    private func giveUp(_ id: UUID) {
        if let gone = waiting.removeValue(forKey: id) { resume(gone, with: nil) }
        if waiting.isEmpty { requestInFlight = false }
        applyFinestWanted()
    }

    /// iOS answered: with a fix, or nil when it found none.
    private func deliver(_ location: CLLocation?) {
        requestInFlight = false
        let all = waiting
        waiting = [:]
        for one in all.values { resume(one, with: location) }
    }

    /// With no fix, the one iOS already had, when it's recent enough for the caller.
    private func resume(_ one: Waiting, with location: CLLocation?) {
        one.continuation.resume(returning: location ?? LocationFixFallback.recent(manager.location, maxAge: one.maxAge))
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let location = locations.last
        Task { @MainActor in self.deliver(location) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.deliver(nil) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in self.authorizationChanged?() }
    }

    // MARK: Permission

    /// Asks for When In Use if iOS hasn't asked yet; the status after.
    func requestWhenInUse() async -> CLAuthorizationStatus {
        guard manager.authorizationStatus == .notDetermined else { return manager.authorizationStatus }
        manager.requestWhenInUseAuthorization()
        // Not asked yet, so iOS shows its prompt: wait for the answer.
        return await waitForAnswer(from: .notDetermined, promptCertain: true)
    }

    private static let askedAlwaysKey = "conduit.location.askedAlways"

    /// Asks for Always (after When In Use). iOS shows its prompt only once;
    /// after that the user changes it in the Settings app.
    func requestAlways() async -> CLAuthorizationStatus {
        let first = await requestWhenInUse()
        guard first == .authorizedWhenInUse else { return first }
        // The first ask shows iOS's prompt, so wait for the answer; later
        // asks may show nothing.
        let firstAsk = !UserDefaults.standard.bool(forKey: Self.askedAlwaysKey)
        UserDefaults.standard.set(true, forKey: Self.askedAlwaysKey)
        manager.requestAlwaysAuthorization()
        return await waitForAnswer(from: .authorizedWhenInUse, promptCertain: firstAsk)
    }

    /// Waits for the user's answer. A prompt makes Conduit inactive, and
    /// it's answered once Conduit is active again (an answer that keeps the
    /// status, like "Keep Only While Using", changes nothing else). If no
    /// prompt shows (iOS asked for Always before), Conduit stays active:
    /// give up soon, unless a prompt is certain.
    private func waitForAnswer(from initial: CLAuthorizationStatus, promptCertain: Bool = false) async -> CLAuthorizationStatus {
        let started = Date()
        var prompted = false
        while Date().timeIntervalSince(started) < 120 {
            try? await Task.sleep(for: .milliseconds(250))
            if manager.authorizationStatus != initial { return manager.authorizationStatus }
            let active = UIApplication.shared.applicationState == .active
            if !active { prompted = true }
            if prompted, active { return manager.authorizationStatus }
            if !promptCertain, !prompted, Date().timeIntervalSince(started) > 1.5, active {
                return manager.authorizationStatus
            }
        }
        return manager.authorizationStatus
    }

    // MARK: Area

    /// Neighbourhood, city, region and country, from Apple's geocoder; nil
    /// when it doesn't answer in time. Reused while the phone stays close.
    func area(for location: CLLocation, timeout: Duration = .milliseconds(1_500)) async -> LocationArea? {
        if let cachedArea, cachedArea.location.distance(from: location) < 300,
           abs(cachedArea.location.timestamp.timeIntervalSince(location.timestamp)) < 1_800 {
            return cachedArea.area
        }
        let geocoder = CLGeocoder()
        let found: LocationArea? = await withCheckedContinuation { continuation in
            let once = LocationOnce()
            geocoder.reverseGeocodeLocation(location) { placemarks, _ in
                let area = placemarks?.first.map(Self.area(from:))
                Task { @MainActor in once.run { continuation.resume(returning: area) } }
            }
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                once.run {
                    geocoder.cancelGeocode()
                    continuation.resume(returning: nil)
                }
            }
        }
        if let found, !found.isEmpty { cachedArea = (location, found) }
        return found
    }

    nonisolated static func area(from placemark: CLPlacemark) -> LocationArea {
        LocationArea(
            name: placemark.subLocality ?? placemark.locality,
            locality: placemark.locality,
            region: placemark.administrativeArea,
            country: placemark.country,
            countryCode: placemark.isoCountryCode
        )
    }
}

/// Runs its body once: whichever of a result and a timeout comes first.
@MainActor
final class LocationOnce {
    private var done = false

    func run(_ body: () -> Void) {
        guard !done else { return }
        done = true
        body()
    }
}
