//
//  ChatCategoryViews.swift
//  Conduit
//
//  The prompts behind chat categories (issue 3658): a chat's New
//  Category…, a heading's Rename… and Delete Category. Asked from the root
//  view, since a chat's menu opens from the open chat's title too, where
//  the Chats list may be under a pushed chat.
//

import SwiftUI

struct ChatCategoryPrompts: ViewModifier {
    @ObservedObject var appState: AppState
    @State private var name = ""

    private var naming: ChatCategoryPrompt? {
        switch appState.chatCategoryPrompt {
        case .new, .rename: return appState.chatCategoryPrompt
        default: return nil
        }
    }

    private var deleting: String? {
        if case .delete(let name) = appState.chatCategoryPrompt { return name }
        return nil
    }

    private var managing: Bool {
        appState.chatCategoryPrompt == .manage
    }

    func body(content: Content) -> some View {
        content
            .alert(
                naming.map(title) ?? "",
                isPresented: Binding(
                    get: { naming != nil },
                    set: { if !$0 { appState.chatCategoryPrompt = nil } }
                ),
                presenting: naming
            ) { prompt in
                TextField(AppLocalization.string("Category name"), text: $name)
                Button(AppLocalization.string("Cancel"), role: .cancel) {}
                Button(isNew(prompt) ? AppLocalization.string("Create") : AppLocalization.string("Save")) {
                    commit(prompt)
                }
                .disabled(BotCategories.clean(name) == nil)
            }
            .confirmationDialog(
                deleting.map { AppLocalization.string("Delete \($0)?") } ?? "",
                isPresented: Binding(
                    get: { deleting != nil },
                    set: { if !$0 { appState.chatCategoryPrompt = nil } }
                ),
                titleVisibility: .visible,
                presenting: deleting
            ) { name in
                Button(AppLocalization.string("Delete Category"), role: .destructive) {
                    Haptics.warning()
                    appState.deleteChatCategory(name)
                }
                Button(AppLocalization.string("Cancel"), role: .cancel) {}
            } message: { _ in
                Text(AppLocalization.string("Its chats go back to the list by date.", table: .chat))
            }
            .sheet(
                isPresented: Binding(
                    get: { managing },
                    set: { if !$0 && appState.chatCategoryPrompt == .manage { appState.chatCategoryPrompt = nil } }
                )
            ) {
                ManageCategoriesSheet(
                    names: appState.listedChatCategories.names,
                    deleteMessage: AppLocalization.string("Its chats go back to the list by date.", table: .chat),
                    onRename: { old, to in
                        appState.renameChatCategory(old, to: to)
                        return nil
                    },
                    onDelete: { name in
                        appState.deleteChatCategory(name)
                        return nil
                    }
                )
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
            .onChange(of: appState.chatCategoryPrompt) { _, prompt in
                if case .rename(let old) = prompt { name = old } else { name = "" }
            }
    }

    private func isNew(_ prompt: ChatCategoryPrompt) -> Bool {
        if case .new = prompt { return true }
        return false
    }

    private func title(_ prompt: ChatCategoryPrompt) -> String {
        isNew(prompt)
            ? AppLocalization.string("New Category")
            : AppLocalization.string("Rename Category")
    }

    private func commit(_ prompt: ChatCategoryPrompt) {
        switch prompt {
        case .new(let session):
            appState.fileChat(session, under: name)
        case .rename(let old):
            appState.renameChatCategory(old, to: name)
        case .delete, .manage:
            break
        }
    }
}
