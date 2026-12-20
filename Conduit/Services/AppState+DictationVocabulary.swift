//
//  AppState+DictationVocabulary.swift
//  Conduit
//
//  The person's dictation words and corrections (DictationVocabularyStore),
//  read from the Hermes on screen once its plugin says it keeps them.
//

import Foundation

extension AppState {
    /// The Hermes on screen keeps the list (plugin 0.298+): its list becomes
    /// this device's, and changes go there. Without it, this device keeps
    /// its own.
    func connectDictationVocabulary() async {
        let keeps = connection != nil && notifierPlugin.reports(DictationVocabulary.capability)
        await DictationVocabularyStore.shared.connect(
            bridge: keeps ? dashboardTicketBridge : nil,
            dashboardID: keeps ? activeDashboardID : nil,
            profile: activeProfile,
            reportedID: activeDashboardID.flatMap { savedDashboardRegistry.dashboard(with: $0)?.hermesID }
        )
    }
}
