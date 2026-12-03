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

    /// `.` and `auto` are Hermes' own: the folder it runs in.
    private var shownFolder: String? {
        guard let folder, !folder.isEmpty, folder != ".", folder.lowercased() != "auto" else { return nil }
        return folder
    }

    var body: some View {
        SettingsCard {
            Button {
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
            Text(AppLocalization.string("\(botName)’s chats and workstreams work here unless you move a chat or a workstream is given a folder.", table: .bots))
                .settingsCaption()
        }
        .task(id: profile) { await load() }
        .sheet(isPresented: $picking) {
            ProjectFolderPickerSheet(rootPath: shownFolder ?? appState.projectFolderPickerRoot, profile: profile) { picked in
                Task { await save(picked) }
            }
            .foldAwareDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .environmentObject(appState)
        }
    }

    private func load() async {
        loadFailed = false
        let answer = await appState.botDefaultFolder(profile)
        guard !Task.isCancelled else { return }
        folder = answer
        loadFailed = answer == nil
    }

    private func save(_ picked: String) async {
        saveError = nil
        let before = folder
        folder = picked
        if let failure = await appState.setBotDefaultFolder(profile, to: picked) {
            folder = before
            saveError = failure
        } else {
            Haptics.selection()
        }
    }
}
