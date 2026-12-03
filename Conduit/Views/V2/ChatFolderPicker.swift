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
    /// The chat a refusal on screen (or held for the closing sheet) is for.
    @State private var failedChat: String?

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
                    guard let chat = folderPickerChat, isOnScreen(chat) else { return }
                    Task { await move(chat, to: folder) }
                }
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
            }
            .alert(AppLocalization.string("Couldn't do that", table: .chat), isPresented: Binding(
                get: { folderMoveFailure != nil }, set: { if !$0 { folderMoveFailure = nil; failedChat = nil } }
            )) {
                Button(AppLocalization.string("OK"), role: .cancel) { folderMoveFailure = nil; failedChat = nil }
            } message: {
                Text(verbatim: folderMoveFailure ?? "")
            }
            // Another chat came on screen (a notification, a link): the picker,
            // and a refusal shown or held for it, were the last one's. The same
            // chat under a new runtime id keeps them.
            .onChange(of: appState.activeSessionId) { _, _ in
                if let chat = failedChat, !isOnScreen(chat) {
                    pendingFolderMoveFailure = nil
                    folderMoveFailure = nil
                    failedChat = nil
                }
                if changesFolder, let chat = folderPickerChat, !isOnScreen(chat) { changesFolder = false }
            }
    }

    private func move(_ chat: String, to folder: String) async {
        // Another chat opened before the task ran: the pick was the earlier one's.
        guard isOnScreen(chat) else { return }
        switch await appState.moveChatOnScreenFolder(to: folder) {
        case .moved: Haptics.selection()
        case .failed(let message):
            // Its chat left the screen meanwhile: the alert would read as the new one's.
            guard isOnScreen(chat) else { break }
            failedChat = chat
            if changesFolder || folderPickerChat != nil { pendingFolderMoveFailure = message } else { folderMoveFailure = message }
        case .superseded: break
        }
    }

    /// The chat is still the one on screen, under a rebound runtime id too.
    private func isOnScreen(_ chat: String) -> Bool {
        chat == appState.activeSessionId || appState.leftChatIsChatOnScreen(chat)
    }
}
