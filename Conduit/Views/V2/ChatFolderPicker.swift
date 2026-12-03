import SwiftUI

/// The chat's ⋯ › Change Folder…: any folder on the chat's host, as the
/// desktop's folder chip moves it. Hermes keeps the folder with the chat,
/// mid-turn too. The pick moves only the chat the picker opened for.
struct ChatFolderPicker: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @Binding var changesFolder: Bool
    /// The chat the picker opened for.
    @Binding var folderPickerChat: String?
    @Binding var folderMoveFailure: String?
    /// A refusal that came while the sheet was up: shown once it's gone.
    @Binding var pendingFolderMoveFailure: String?

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $changesFolder, onDismiss: {
                // An alert can't come up over the closing sheet.
                folderPickerChat = nil
                if let pending = pendingFolderMoveFailure {
                    pendingFolderMoveFailure = nil
                    folderMoveFailure = pending
                }
            }) {
                let far = appState.farChat
                ProjectFolderPickerSheet(rootPath: appState.chatWorkspaceFolder(far: far) ?? appState.projectFolderPickerRoot(far: far),
                                         profile: appState.workspaceProfile(far: far), far: far) { folder in
                    guard let chat = folderPickerChat, chat == appState.activeSessionId else { return }
                    Task { await move(chat, to: folder) }
                }
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
            }
            .alert(AppLocalization.string("Couldn't do that", table: .chat), isPresented: Binding(
                get: { folderMoveFailure != nil }, set: { if !$0 { folderMoveFailure = nil } }
            )) {
                Button(AppLocalization.string("OK"), role: .cancel) { folderMoveFailure = nil }
            } message: {
                Text(verbatim: folderMoveFailure ?? "")
            }
            // Another chat came on screen (a notification, a link): the picker was the last one's.
            .onChange(of: appState.activeSessionId) { _, open in
                guard open != folderPickerChat else { return }
                // A refusal held for the closing sheet was the last chat's.
                pendingFolderMoveFailure = nil
                if changesFolder { changesFolder = false }
            }
    }

    private func move(_ chat: String, to folder: String) async {
        // Another chat opened before the task ran: the pick was the earlier one's.
        guard chat == appState.activeSessionId else { return }
        switch await appState.moveChatOnScreenFolder(to: folder) {
        case .moved: Haptics.selection()
        case .failed(let message):
            // Its chat left the screen meanwhile: the alert would read as the new one's.
            guard chat == appState.activeSessionId else { break }
            if changesFolder || folderPickerChat != nil { pendingFolderMoveFailure = message } else { folderMoveFailure = message }
        case .superseded: break
        }
    }
}
