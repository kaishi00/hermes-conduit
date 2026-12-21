//
//  AppState+AccountRestrictions.swift
//  Conduit
//
//  What the dashboard in use refused to this account (issue 5183,
//  AccountRestrictions.swift), and the reads that teach it.
//

import Foundation

extension AppState {
    /// The surfaces the dashboard in use refused to this account.
    var restrictedSurfaces: Set<RestrictedSurface> {
        accountRestrictions.surfaces(for: activeDashboardID)
    }

    func isRestricted(_ surface: RestrictedSurface) -> Bool {
        restrictedSurfaces.contains(surface)
    }

    /// A read that loads `surface` failed: true, and the surface recorded as
    /// refused on `dashboardID`, when the failure is the server refusing
    /// this account. The caller then shows the restricted state, not its
    /// error. Any other failure changes nothing here.
    @discardableResult
    func noteSurfaceRefusal(_ surface: RestrictedSurface, _ error: Error, dashboardID: UUID?) -> Bool {
        guard AccountRefusal.matches(error) else { return false }
        setSurface(surface, restricted: true, dashboardID: dashboardID)
        return true
    }

    /// A read that loads `surface` answered: whatever it refused before, the
    /// account has it now.
    func noteSurfaceOpened(_ surface: RestrictedSurface, dashboardID: UUID?) {
        setSurface(surface, restricted: false, dashboardID: dashboardID)
    }

    func setSurface(_ surface: RestrictedSurface, restricted: Bool, dashboardID: UUID?) {
        var next = accountRestrictions
        guard next.set(surface, restricted: restricted, for: dashboardID) else { return }
        accountRestrictions = next
        defaults.set(next.stored, forKey: AccountRestrictions.key)
    }

    /// Settings home's one look at the profile's settings, so its rows are
    /// greyed before anyone opens one: only where nothing is known yet for
    /// this dashboard, once per launch.
    func probeProfileSettingsRestriction() async {
        guard isConnected, let owner = currentDashboardRuntimeOwner(),
              let dashboardID = owner.dashboardID,
              !isRestricted(.profileSettings),
              !profileSettingsProbed.contains(dashboardID) else { return }
        profileSettingsProbed.insert(dashboardID)
        do {
            _ = try await readKeepingAnswer(KeptRoute.config, profile: activeProfile, owner: owner)
            noteSurfaceOpened(.profileSettings, dashboardID: dashboardID)
        } catch {
            noteSurfaceRefusal(.profileSettings, error, dashboardID: dashboardID)
        }
    }
}
