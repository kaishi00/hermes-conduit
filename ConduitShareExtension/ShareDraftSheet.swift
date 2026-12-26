//
//  ShareDraftSheet.swift
//  ConduitShareExtension
//
//  The share sheet's page: what was shared, what was left out and why, what
//  Hermes should do with it (chat about it, sort it out, remember it), and
//  the chat it goes to (a new chat, or a recent one from the list Conduit
//  keeps for its widgets: titles and ids only), or a bot someone shares
//  with this device.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ShareDraftSheet: View {
    @ObservedObject var model: ShareDraftModel

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(Text(verbatim: "Conduit"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
        .tint(Self.accent)
        .environment(\.locale, AppLocalization.locale)
    }

    /// Conduit's default accent (amber), so the sheet reads as Conduit's.
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.88, green: 0.67, blue: 0.28, alpha: 1)
            : UIColor(red: 0.55, green: 0.37, blue: 0.13, alpha: 1)
    })

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .collecting:
            ProgressView {
                Text("Reading what you shared…")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready, .saving:
            form
        case .saved:
            saved
        case .failed where model.collection.isEmpty && !model.collection.problems.isEmpty:
            // Nothing could be added: what was left out, and why, as a
            // list that scrolls however many there are (#1747).
            Form { leftOut }
        case .failed(let message):
            ContentUnavailableView {
                Label {
                    Text(verbatim: message)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        switch model.phase {
        case .saved:
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    model.done()
                } label: {
                    Text("Done")
                }
            }
        default:
            ToolbarItem(placement: .cancellationAction) {
                Button(role: .cancel) {
                    model.cancel()
                } label: {
                    Text("Cancel")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    model.save()
                } label: {
                    if model.action.sendsOnPickup {
                        Text("Send")
                    } else {
                        Text("Add")
                    }
                }
                .disabled(model.phase != .ready)
                .accessibilityHint(model.action.sendsOnPickup
                    ? Text("Conduit sends it to Hermes when it opens.")
                    : Text("Saves the draft for Conduit. Nothing is sent."))
            }
        }
    }

    // MARK: The draft

    /// What the share left out, and why.
    private var leftOut: some View {
        Section {
            ForEach(Array(model.collection.problems.enumerated()), id: \.offset) { _, problem in
                Label {
                    Text(verbatim: problem.message(composerLimitMegabytes: model.composerLimitMegabytes))
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
        } header: {
            Text("Left out")
        }
    }

    private var form: some View {
        Form {
            Section {
                if !model.collection.text.isEmpty {
                    Text(verbatim: model.collection.text)
                        .font(.callout)
                        .lineLimit(8)
                        .textSelection(.enabled)
                }
                ForEach(model.collection.attachments, id: \.storedName) { attachment in
                    attachmentRow(attachment)
                }
            } header: {
                Text("Draft")
            }

            if !model.collection.problems.isEmpty {
                leftOut
            }

            if model.offersHermes { hermes }
            sharedBots
        }
        .disabled(model.phase == .saving)
    }

    /// One's own Hermes: what it should do, and the chat it goes to.
    @ViewBuilder
    private var hermes: some View {
        Section {
            ForEach(ShareDraftAction.allCases, id: \.self) { action in
                chatRow(
                    title: Self.title(for: action),
                    systemImage: Self.symbol(for: action),
                    isSelected: model.action == action
                ) {
                    model.action = action
                }
            }
        } header: {
            Text("What should Hermes do?")
        } footer: {
            switch model.action {
            case .chat:
                EmptyView()
            case .sortOut:
                Text("Hermes turns anything with a date into events and reminders, as your calendar sharing in Conduit allows. It's sent in a new chat when Conduit opens.")
            case .remember:
                Text("Hermes keeps what's worth knowing in its memory, not word for word. What you shared stays in the chat. It's sent in a new chat when Conduit opens.")
            }
        }
        .disabled(model.guest != nil)

        if model.workspaces.count > 1 {
            Section {
                Picker(selection: Binding(
                    get: { model.workspaceID },
                    set: { if let id = $0 { model.selectWorkspace(id) } }
                )) {
                    ForEach(model.workspaces, id: \.id) { workspace in
                        Text(verbatim: Self.label(for: workspace)).tag(Optional(workspace.id))
                    }
                } label: {
                    Text("Workspace")
                }
            }
        }

        Section {
            chatRow(
                title: Text("New chat"),
                systemImage: "square.and.pencil",
                isSelected: model.guest == nil && (model.target == .newChat || model.action.sendsOnPickup)
            ) {
                model.select(.newChat)
            }
            // Sort it out and Remember it always start a chat of their own.
            ForEach(model.action.sendsOnPickup ? [] : model.chats, id: \.reference) { choice in
                chatRow(
                    title: Text(verbatim: choice.title),
                    subtitle: choice.reference.botLabel,
                    systemImage: choice.isPinned ? "pin" : "bubble.left",
                    isSelected: model.guest == nil && model.target == .conversation(choice.reference)
                ) {
                    model.select(.conversation(choice.reference))
                }
            }
        } header: {
            if let workspace = model.workspace, model.workspaces.count == 1 {
                Text(verbatim: Self.label(for: workspace))
            } else {
                Text("Chat")
            }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if !model.action.sendsOnPickup, model.snapshot == nil || model.workspaces.isEmpty {
                    Text("Open Conduit once to see your recent chats here.")
                }
                if !model.action.sendsOnPickup, model.guests.isEmpty {
                    Text("Conduit shows this draft in the chat for you to review. Nothing is sent until you send it.")
                }
            }
        }
    }

    /// The bots other people share with this device, under who shares them.
    @ViewBuilder
    private var sharedBots: some View {
        ForEach(model.owners) { group in
            Section {
                ForEach(group.bots) { target in
                    chatRow(title: Text(verbatim: target.botName), systemImage: "person.crop.circle",
                            isSelected: model.guest == target.guest) {
                        model.select(target.guest)
                    }
                }
            } header: {
                Text(verbatim: String(format: AppLocalization.string("Shared by %@"), group.name))
            } footer: {
                if group.id == model.owners.last?.id, !model.action.sendsOnPickup {
                    Text("Conduit shows this draft in the chat for you to review. Nothing is sent until you send it.")
                }
            }
        }
    }

    private func attachmentRow(_ attachment: ShareDraftAttachment) -> some View {
        HStack(spacing: 12) {
            Image(systemName: Self.symbol(for: attachment))
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: attachment.displayName)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Text(verbatim: ByteCountFormatter.string(fromByteCount: attachment.byteCount, countStyle: .binary))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func chatRow(
        title: Text,
        subtitle: String? = nil,
        systemImage: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    title
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if let subtitle, !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        // Titles in the text colour, not the tint: these are choices.
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: Saved

    private var saved: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 56))
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Group {
                if model.action.sendsOnPickup {
                    Text("Ready to send")
                } else {
                    Text("Draft ready")
                }
            }
            .font(.title2.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
            Group {
                if model.action.sendsOnPickup {
                    Text("Open Conduit and it sends this to Hermes in a new chat. It waits there for a day.")
                } else {
                    Text("Open Conduit to review it and send it. It waits there for a day.")
                }
            }
            .multilineTextAlignment(.center)
            .foregroundStyle(.secondary)
            if model.notifiesWhenSaved {
                Text("Tap the notification to go straight there.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(maxWidth: 480, maxHeight: .infinity)
        .frame(maxWidth: .infinity)
    }

    // MARK: -

    static func label(for workspace: WidgetWorkspaceSnapshot) -> String {
        workspace.profileLabel.isEmpty ? workspace.dashboardLabel : "\(workspace.dashboardLabel) · \(workspace.profileLabel)"
    }

    static func title(for action: ShareDraftAction) -> Text {
        switch action {
        case .chat: Text("Chat about it")
        case .sortOut: Text("Sort it out")
        case .remember: Text("Remember it")
        }
    }

    static func symbol(for action: ShareDraftAction) -> String {
        switch action {
        case .chat: "bubble.left.and.bubble.right"
        case .sortOut: "calendar.badge.plus"
        case .remember: "brain"
        }
    }

    static func symbol(for attachment: ShareDraftAttachment) -> String {
        let type = attachment.typeIdentifier.flatMap(UTType.init)
            ?? UTType(filenameExtension: (attachment.displayName as NSString).pathExtension)
        if type?.conforms(to: .image) == true { return "photo" }
        if type?.conforms(to: .movie) == true { return "film" }
        if type?.conforms(to: .pdf) == true { return "doc.richtext" }
        return "doc"
    }
}
