//
//  GoalPauseNotice.swift
//  Conduit
//
//  Over the field while a typed message would go into a running turn of a
//  chat with a goal: Hermes pauses the goal for words the turn takes in,
//  steered or redirected (`pause_interrupted_goal`, Hermes 1.0.8+; an older
//  one doesn't, hence "can"). Queued words, and files, run as a turn of
//  their own and the goal goes on after it (desktop issue 2623).
//

import SwiftUI

struct GoalPauseNotice: View {
    /// Observed here, not by the composer: a goal's change redraws this line.
    @ObservedObject var store: SessionControlStore
    let queue: () -> Void

    /// `speaksSessionAuthority`: the chat runs in Hermes' gateway; `hermes
    /// dashboard` runs the turn itself and never pauses the goal.
    static func applies(
        to action: ComposerAction, hasText: Bool, isSlashCommand: Bool, speaksSessionAuthority: Bool
    ) -> Bool {
        guard hasText, !isSlashCommand, speaksSessionAuthority else { return false }
        return action == .steer || action == .interrupt
    }

    var body: some View {
        if store.snapshot.goal?.isActive == true {
            HStack(spacing: 8) {
                Image(systemName: "target")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(verbatim: AppLocalization.string("Sent now, this message can pause the goal. Queue it to keep the goal going.", table: .chat))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(action: queue) {
                    Text(verbatim: BusyInputMode.queue.title)
                        .scaledFont(.footnote.weight(.semibold))
                        .foregroundStyle(Color.conduitAccent)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("composer.goal-pause")
        }
    }
}
