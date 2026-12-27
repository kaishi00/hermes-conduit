//
//  ArtifactRemovalViews.swift
//  Conduit
//
//  What the Artifacts lists show for Remove from Artifacts and Delete from
//  Host: the bar while picking several, the note with Undo after a removal,
//  and the sheet that lists every file a delete would take before it does.
//

import SwiftUI

/// Where a removal was made: the list can show another dashboard by the
/// time it's undone.
struct ArtifactRemovalStore: Equatable {
    let dashboard: UUID?
    let profiles: [String]
}

struct ArtifactRemovedNote: Equatable {
    enum Kind {
        case removed, partlyRemoved
        /// An Undo or a Put Back that wasn't taken, or only in part.
        case notBack, partlyBack

        var text: String {
            switch self {
            case .removed:
                return AppLocalization.string("Removed from Artifacts. Nothing on your Hermes host was deleted.", table: .chat)
            case .partlyRemoved:
                return AppLocalization.string("Not everything was taken out, so some may still be listed.", table: .chat)
            case .notBack:
                return AppLocalization.string("Couldn’t put back in Artifacts", table: .chat)
            case .partlyBack:
                return AppLocalization.string("Not everything was put back in Artifacts.", table: .chat)
            }
        }

        var button: String {
            switch self {
            case .removed, .partlyRemoved: return AppLocalization.string("Undo")
            case .notBack, .partlyBack: return AppLocalization.string("Try Again")
            }
        }
    }

    /// What its button puts back, and where: what was taken out, or what an
    /// Undo or a Put Back left.
    let taken: [ArtifactRemovalClient.Taken]
    let kind: Kind
    let store: ArtifactRemovalStore
}

/// A delete, from the host's check to what stayed.
struct ArtifactDeletion: Identifiable, Equatable {
    let id = UUID()
    let dashboard: UUID?
    /// Nil while the host is asked.
    var files: [ArtifactRemovalClient.CheckedFile]?
    /// Everything the list's profiles have saved, read as the files were
    /// checked; nil when it couldn't be, which the sheet says.
    var saved: [ArtifactItem]?
    var isDeleting = false
    /// Everything that didn't go, once it ran and something meant to stayed.
    var left: [ArtifactRemovalClient.Outcome]?
}

/// The bar under a list whose artifacts are being picked. `chosen` are the
/// ones picked that the list shows now, which are all it ever acts on.
struct ArtifactSelectionBar: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let offersRemove: Bool
    let offersDelete: Bool
    let removable: Int
    let deletable: Int
    let allChosen: Bool
    let isBusy: Bool
    let toggleAll: () -> Void
    let remove: () -> Void
    let delete: () -> Void
    let done: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Button(allChosen ? AppLocalization.string("Deselect All") : AppLocalization.string("Select All"), action: toggleAll)
                Spacer(minLength: 12)
                Button(AppLocalization.string("Done"), action: done)
                    .fontWeight(.semibold)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { actions }
                VStack(spacing: 8) { actions }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    @ViewBuilder
    private var actions: some View {
        if offersRemove {
            Button(action: remove) {
                label(AppLocalization.string("Remove from Artifacts", table: .chat), count: removable)
            }
            .buttonStyle(.bordered)
            .disabled(removable == 0 || isBusy)
        }
        if offersDelete {
            Button(role: .destructive, action: delete) {
                label(AppLocalization.string("Delete from Host…", table: .chat), count: deletable)
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .disabled(deletable == 0 || isBusy)
        }
    }

    private func label(_ title: String, count: Int) -> some View {
        Text(verbatim: count == 0 ? title : "\(title) (\(count))")
            .scaledFont(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 28)
    }
}

/// After Remove from Artifacts: what happened, and the way back.
struct ArtifactRemovedNotice: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let kind: ArtifactRemovedNote.Kind
    let undo: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(verbatim: kind.text)
                .scaledFont(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(kind.button, action: undo)
                .scaledFont(.footnote.weight(.semibold))
            Button(action: close) {
                Image(systemName: "xmark")
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(AppLocalization.string("Close"))
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }
}

/// What Delete from Host is about to do, file by file: each one's real
/// place on the host, and which of those picked stay and why.
struct ArtifactDeleteSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let deletion: ArtifactDeletion
    let delete: () -> Void
    let close: () -> Void

    private var going: [ArtifactRemovalClient.CheckedFile] {
        deletion.left == nil ? (deletion.files ?? []).filter { $0.stays == nil } : []
    }

    private var staying: [ArtifactRemovalClient.Outcome] {
        deletion.left ?? (deletion.files ?? []).compactMap { file in
            file.stays.map { ArtifactRemovalClient.Outcome(file: file, status: $0) }
        }
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(Text(AppLocalization.string("Delete from Host", table: .chat)))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(going.isEmpty && deletion.files != nil ? AppLocalization.string("Done") : AppLocalization.string("Cancel"),
                               action: close)
                            .disabled(deletion.isDeleting)
                    }
                }
        }
        .interactiveDismissDisabled(deletion.isDeleting)
        .foldAwareDetents([.medium, .large])
    }

    @ViewBuilder
    private var content: some View {
        if deletion.files == nil {
            ProgressView(AppLocalization.string("Checking which files would go…", table: .chat))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                Section {
                    ForEach(going) { file in
                        line(file, detail: detail(file), warning: ArtifactPinsClient.savedWithoutCopy(file.item, in: deletion.saved ?? [])
                             ? AppLocalization.string("Saved without a copy, so it won’t open from Saved any more.", table: .chat) : nil)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(title)
                            .scaledFont(.headline)
                            .foregroundStyle(.primary)
                        if !going.isEmpty {
                            Text(AppLocalization.string("The files themselves go from the host, for every chat and app that uses them. This can’t be undone. Copies kept in Saved stay.", table: .chat))
                                .scaledFont(.subheadline)
                                .foregroundStyle(.secondary)
                            if deletion.saved == nil {
                                Text(AppLocalization.string("Couldn’t check Saved. A file saved without a copy won’t open from there any more.", table: .chat))
                                    .scaledFont(.subheadline)
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                    .textCase(nil)
                    .padding(.bottom, 6)
                }
                if !staying.isEmpty {
                    Section {
                        ForEach(staying) { outcome in
                            line(outcome.file, detail: outcome.status.text, warning: nil)
                        }
                    } header: {
                        if !going.isEmpty { Text(AppLocalization.string("These stay", table: .chat)) }
                    }
                }
            }
            // Outside the list, so a long one never scrolls it away.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !going.isEmpty { deleteButton }
            }
        }
    }

    private var title: String {
        if let left = deletion.left {
            return ArtifactRemovalClient.isUnconfirmed(left)
                ? AppLocalization.string("Couldn’t confirm the deletion", table: .chat)
                : AppLocalization.string("Some files weren’t deleted", table: .chat)
        }
        return going.isEmpty ? AppLocalization.string("Nothing here can be deleted from the host", table: .chat)
            : AppLocalization.string("Delete these files from your Hermes host?", table: .chat)
    }

    private var deleteButton: some View {
        Button(role: .destructive, action: delete) {
            HStack(spacing: 8) {
                if deletion.isDeleting { ProgressView() }
                Text(deletion.isDeleting ? AppLocalization.string("Deleting…", table: .chat)
                     : AppLocalization.string("Delete from Host", table: .chat))
            }
            .scaledFont(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
        .disabled(deletion.isDeleting)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
        .accessibilityIdentifier("artifacts.delete-from-host")
    }

    private func detail(_ file: ArtifactRemovalClient.CheckedFile) -> String? {
        if file.isLink {
            return AppLocalization.string("A link on the host. Only the link goes, and the file it points to stays.", table: .chat)
        }
        return file.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
    }

    private func line(_ file: ArtifactRemovalClient.CheckedFile, detail: String?, warning: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: file.item.name)
                .scaledFont(.body.weight(.semibold))
            Text(verbatim: file.path ?? file.item.path ?? file.item.hostID)
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if let detail {
                Text(verbatim: detail)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            if let warning {
                Text(verbatim: warning)
                    .scaledFont(.caption)
                    .foregroundStyle(.red)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
