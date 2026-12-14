import SwiftUI

/// What a self-improvement review changed (desktop issue 1757), in its card:
/// what was added, changed and removed in memory, the user profile and
/// skills, each with Open for the file it landed in.
struct ReviewChangesList: View {
    let changes: [ReviewChange]
    let open: (ReviewChange) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(ReviewChange.Action.allCases, id: \.self) { action in
                let group = changes.filter { $0.action == action }
                if !group.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(Self.label(action).uppercased())
                            .scaledFont(.caption2.weight(.bold))
                            .tracking(0.6)
                            .foregroundStyle(.secondary)
                        ForEach(group) { change in
                            row(change)
                        }
                    }
                }
            }
        }
    }

    static func label(_ action: ReviewChange.Action) -> String {
        switch action {
        case .added: return AppLocalization.string("Added", table: .chat)
        case .changed: return AppLocalization.string("Changed", table: .chat)
        case .removed: return AppLocalization.string("Removed", table: .chat)
        }
    }

    private func row(_ change: ReviewChange) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(ReviewChanges.place(change))
                    .scaledFont(.callout.weight(.semibold))
                if let text = change.text {
                    Text(text)
                        .scaledFont(.callout)
                        .textSelection(.enabled)
                }
                if let before = change.before {
                    Text(AppLocalization.string("Was: \(before)", table: .chat))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if change.openFolder != nil {
                Button {
                    Haptics.light()
                    open(change)
                } label: {
                    Text("Open")
                        .scaledFont(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .background(Color.conduitAccent.opacity(0.14), in: Capsule())
                // VoiceOver: "Open, Skill deploy · references/ci.md".
                .accessibilityValue(Text(ReviewChanges.place(change)))
            }
        }
    }
}

/// A changed file in the Folder's editor, its folder (the memory folder, or
/// the skill's) as the root, so it can be edited and saved as any file there.
struct ReviewChangeFileSheet: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var explorer = WorkspaceExplorer()
    let change: ReviewChange
    let profile: String
    @State private var entry: WorkspaceEntry?

    var body: some View {
        Group {
            if let entry {
                WorkspaceFileSheet(explorer: explorer, entry: entry)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            guard entry == nil, let folder = change.openFolder, let path = change.path else { return }
            explorer.attach(appState, far: appState.farChat)
            await explorer.open(root: folder, profile: profile)
            let found = await explorer.reveal(path)
            await explorer.view(found)
            entry = found
        }
        .onDisappear { explorer.closeFile() }
    }
}
