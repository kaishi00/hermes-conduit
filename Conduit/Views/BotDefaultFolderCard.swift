import SwiftUI

/// Edit Bot's Default working directory: the bot's own `terminal.cwd`,
/// where its chats and workstreams work unless a chat is moved (the chat's
/// ⋯ menu, Change Folder…) or a workstream is given a folder. The same key
/// as Settings > Approvals & safety > Default working directory, for this
/// bot's profile; the desktop's Edit Bot has the same row.
struct BotDefaultFolderCard: View {
    @EnvironmentObject private var appState: AppState
    let profile: String
    let botName: String
    /// Nil until Hermes answers; "" when the bot has none of its own.
    @State private var folder: String?
    @State private var loadFailed = false
    @State private var picking = false
    @State private var saveError: String?
    /// The folder Hermes last confirmed: a failed save goes back to it.
    @State private var confirmedFolder: String?
    /// The dashboard the folder shown was read from; a save goes only there.
    @State private var readFrom: UUID?
    /// Counts saves, so an earlier one that fails doesn't undo a newer pick.
    @State private var saves = 0
    /// Counts reads: a pick or a save from before the last read (another
    /// dashboard's) changes nothing on the card, and saves nothing.
    @State private var reads = 0
    /// The read the open picker belongs to.
    @State private var pickerRead = 0

    /// `.` and `auto` are Hermes' own: the folder it runs in.
    private var shownFolder: String? {
        guard let folder, !folder.isEmpty, folder != ".", folder.lowercased() != "auto" else { return nil }
        return folder
    }

    var body: some View {
        SettingsCard {
            Button {
                pickerRead = reads
                picking = true
            } label: {
                SettingsLinkRow(
                    title: AppLocalization.string("Default working directory"),
                    value: folder == nil
                        ? (loadFailed ? "—" : AppLocalization.string("Loading…"))
                        : (shownFolder.map { ($0 as NSString).lastPathComponent } ?? AppLocalization.string("Where Hermes runs", table: .bots))
                )
            }
            .buttonStyle(.plain)
            .disabled(folder == nil)
            .accessibilityValue(Text(verbatim: shownFolder ?? ""))
            if let shownFolder {
                Text(verbatim: shownFolder)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            if let saveError {
                Text(verbatim: saveError)
                    .scaledFont(.footnote)
                    .foregroundStyle(.red)
            }
            if loadFailed {
                Button(AppLocalization.string("Try Again")) { Task { await load() } }
                    .buttonStyle(.settings)
            }
            Text(AppLocalization.string("\(botName)’s new chats and workstreams work here unless you move a chat or a workstream is given a folder.", table: .bots))
                .settingsCaption()
        }
        // Another dashboard's bot of the same name is another bot: read again.
        .task(id: "\(appState.activeDashboardID?.uuidString ?? "")\n\(profile)") { await load() }
        .sheet(isPresented: $picking) {
            ProjectFolderPickerSheet(rootPath: shownFolder ?? appState.projectFolderPickerRoot, profile: profile) { picked in
                let read = pickerRead
                Task { await save(picked, read: read) }
            }
            .foldAwareDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .environmentObject(appState)
        }
    }

    private func load() async {
        reads += 1
        let read = reads
        // A picker open on the last read's folders closes with it.
        picking = false
        loadFailed = false
        folder = nil
        saveError = nil
        let dashboard = appState.activeDashboardID
        let answer = await appState.botDefaultFolder(profile)
        // A later read (Try Again, another dashboard) answers for itself.
        guard !Task.isCancelled, read == reads, dashboard == appState.activeDashboardID else { return }
        folder = answer
        confirmedFolder = answer
        readFrom = dashboard
        loadFailed = answer == nil
    }

    private func save(_ picked: String, read: Int) async {
        // Picked against another read's folder (another dashboard's): nothing is saved.
        guard read == reads, readFrom == appState.activeDashboardID else { return }
        saveError = nil
        saves += 1
        let save = saves
        folder = picked
        let failure = await appState.setBotDefaultFolder(profile, to: picked)
        guard read == reads, readFrom == appState.activeDashboardID else { return }
        if let failure {
            if save == saves {
                folder = confirmedFolder
                saveError = failure
            }
        } else {
            confirmedFolder = picked
            if save == saves { Haptics.selection() }
        }
    }
}
