import Foundation
import WidgetKit

struct NeedsYouWidgetRequest: Identifiable {
    let id = UUID()
}

extension AppState {
    private var needsYouWidgetStore: NeedsYouWidgetStore? {
        needsYouWidgetStoreOverride ?? (defaults === UserDefaults.standard ? NeedsYouWidgetStore.production : nil)
    }

    /// What the Needs you list shows once a foreground pass of the dashboard
    /// on screen finished: every profile's waits and the other combined
    /// dashboards', the same waits the app icon badge counts. The extension
    /// has no route to the host.
    func publishNeedsYouWidget(dashboardID: UUID?, generation: UInt64, now: Date = Date()) {
        guard generation == needsYouWidgetGeneration, let dashboardID,
              activeDashboardID == dashboardID, needsYou.dashboardID == dashboardID,
              actingOnRuntimeOnScreen, isConnected, !showLogin else { return }
        let waits = needsYou.everyItem
        let snapshot = NeedsYouWidgetSnapshot(
            approvals: waits.filter { $0.kind == .approval }.count,
            questions: waits.filter { $0.kind == .question }.count,
            workstreams: waits.filter { $0.kind == .workstream }.count,
            fetchedAt: now
        )
        let store = needsYouWidgetStore
        if (try? store?.publish(snapshot)) == true { reloadNeedsYouWidget() }
    }

    var presentedNeedsYouWidgetRequest: NeedsYouWidgetRequest? {
        isConnected && !showLogin ? needsYouWidgetRequest : nil
    }

    func clearNeedsYouWidget() {
        // Also invalidate an outstanding read across A → B → A, even if
        // there was no snapshot to remove when the workspace changed.
        needsYouWidgetGeneration &+= 1
        let store = needsYouWidgetStore
        if (try? store?.clear()) == true { reloadNeedsYouWidget() }
    }

    func reloadNeedsYouWidget() {
        if let needsYouWidgetReloadOverride { return needsYouWidgetReloadOverride() }
        guard needsYouWidgetStoreOverride == nil else { return }
        WidgetCenter.shared.reloadTimelines(ofKind: ConduitWidgetKind.needsYou)
    }
}
