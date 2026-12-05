import Foundation

/// A bot on the Bots widget (issue 3666): its name, the workspace and Bot
/// Chat a tap opens, and what orders it.
struct WidgetBot: Hashable, Identifiable {
    let workspace: WidgetWorkspaceID
    let reference: WidgetConversationReference
    let name: String
    let isPinned: Bool
    let recency: Double

    var id: String { "\(workspace.dashboardID.uuidString)/\(reference.botName ?? "")" }

    /// The bot's profile id, as its picture is keyed (NotificationAvatars).
    var profile: String { reference.botName ?? "" }

    /// Opens its Bot Chat, as a launcher widget picked on it does.
    var link: URL? { WidgetLaunchLink(action: .resume, workspace: workspace, reference: reference)?.url }

    /// One letter for a bot with no picture.
    var initial: String { name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "?" }
}

/// The bots the Bots widget lists: the Bot Chats of the workspace in use,
/// as the app last published them, each bot once, pinned bots first, then
/// the ones talked to last.
enum WidgetBots {
    static func bots(in snapshot: WidgetSnapshot?) -> [WidgetBot] {
        guard let snapshot else { return [] }
        // The workspace in use only: each publish carries the whole roster,
        // and another profile's older record may still hold a bot since
        // deleted or hidden.
        let workspace = snapshot.currentWorkspaceID.flatMap { id in snapshot.workspaces.first { $0.id == id } }
            ?? snapshot.workspaces.max(by: { $0.recency < $1.recency })
        guard let workspace else { return [] }
        var byName: [String: WidgetBot] = [:]
        for choice in workspace.choices where choice.reference.kind == .bot {
            guard let botName = choice.reference.botName, !botName.isEmpty else { continue }
            let label = (choice.reference.botLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = choice.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let bot = WidgetBot(
                workspace: workspace.id,
                reference: choice.reference,
                name: !label.isEmpty ? label : !title.isEmpty ? title : botName,
                isPinned: choice.isPinned,
                recency: choice.recency
            )
            let key = botName.lowercased()
            if let held = byName[key], held.recency >= bot.recency { continue }
            byName[key] = bot
        }
        return byName.values.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            if lhs.recency != rhs.recency { return lhs.recency > rhs.recency }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}
