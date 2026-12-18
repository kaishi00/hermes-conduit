import Foundation
import WidgetKit

struct NeedsYouWidgetRequest: Identifiable {
    let id = UUID()
}

extension AppState {
    /// Only the successful foreground wait read for the actual profile on
    /// screen can publish. The extension has no route to the host.
    func publishNeedsYouWidget(profile: String, dashboardID: UUID?, now: Date = Date()) {
        guard let dashboardID, activeDashboardID == dashboardID, needsYou.dashboardID == dashboardID,
              actingOnRuntimeOnScreen, isConnected, !showLogin,
              profilesMatch(profile, activeProfile) else { return }
        let waits = needsYou.items.filter { profilesMatch($0.profile, profile) }
        let snapshot = NeedsYouWidgetSnapshot(
            approvals: waits.filter { $0.kind == .approval }.count,
            questions: waits.filter { $0.kind == .question }.count,
            workstreams: waits.filter { $0.kind == .workstream }.count,
            fetchedAt: now
        )
        let store = needsYouWidgetStoreOverride ?? NeedsYouWidgetStore.production
        if (try? store?.publish(snapshot)) == true { reloadNeedsYouWidget() }
    }

    func clearNeedsYouWidget() {
        let store = needsYouWidgetStoreOverride ?? NeedsYouWidgetStore.production
        if (try? store?.clear()) == true { reloadNeedsYouWidget() }
    }

    private func reloadNeedsYouWidget() {
        guard needsYouWidgetStoreOverride == nil else { return }
        WidgetCenter.shared.reloadTimelines(ofKind: ConduitWidgetKind.needsYou)
    }
}
