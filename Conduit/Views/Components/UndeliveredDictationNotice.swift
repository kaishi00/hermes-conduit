//
//  UndeliveredDictationNotice.swift
//  Conduit
//
//  A Hermes dictation whose words never came, above the composer: its
//  recording is still on this iPhone (DictationClipInbox), so Retry sends
//  it again and Delete lets it go. Shown until one of them is tapped,
//  after a restart too. Minimize folds it to one short line that keeps
//  Retry; a tap on that line shows it in full again.
//

import SwiftUI

struct UndeliveredDictationNotice: View {
    @ObservedObject var inbox: DictationClipInbox
    /// The host and profile the composer dictates for; nil offers nothing.
    let identity: String?
    /// Recordings whose words are already on their way to a draft.
    var delivering: Set<UUID> = []
    let onRetry: (DictationClip) -> Void

    @State private var confirmingDelete: DictationClip?

    var body: some View {
        let clips = inbox.offered(for: identity, delivering: delivering)
        if !clips.isEmpty {
            VStack(spacing: 0) {
                ForEach(clips) { clip in
                    if inbox.minimized.contains(clip.id) {
                        minimizedRow(clip)
                    } else {
                        row(clip)
                    }
                }
            }
            .confirmationDialog(
                AppLocalization.string("Delete this recording? Its words haven't been transcribed.", table: .voice),
                isPresented: Binding(
                    get: { confirmingDelete != nil },
                    set: { if !$0 { confirmingDelete = nil } }
                ),
                titleVisibility: .visible,
                presenting: confirmingDelete
            ) { clip in
                Button(AppLocalization.string("Delete"), role: .destructive) {
                    inbox.delivered(clip.id)
                }
                Button(AppLocalization.string("Cancel"), role: .cancel) {}
            }
        }
    }

    private func row(_ clip: DictationClip) -> some View {
        let message = AppLocalization.string("Your \(VoiceMessage.durationLabel(clip.duration)) dictation wasn't transcribed. Its recording is saved.", table: .voice)
        return HStack(alignment: .center, spacing: 8) {
            Image(systemName: "waveform.badge.exclamationmark")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(message)
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if inbox.retrying.contains(clip.id) {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 28, height: 28)
                    .accessibilityLabel(AppLocalization.string("Transcribing"))
            } else {
                Button {
                    onRetry(clip)
                } label: {
                    Text(AppLocalization.string("Retry"))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .scaledFont(.footnote.weight(.semibold))
                .buttonStyle(.borderless)
                .accessibilityValue(Text(message))
                Button {
                    confirmingDelete = clip
                } label: {
                    Image(systemName: "trash")
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Delete"))
                .accessibilityValue(Text(message))
            }
            Button {
                inbox.setMinimized(clip.id, true)
            } label: {
                Image(systemName: "chevron.down")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLocalization.string("Minimize", table: .voice))
            .accessibilityHint(Text(AppLocalization.string("Keeps the recording and Retry on one short line.", table: .voice)))
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 2)
        .accessibilityIdentifier("composer.undeliveredDictation.\(clip.id.uuidString)")
    }

    /// The minimized notice: one short line, Retry still in reach.
    private func minimizedRow(_ clip: DictationClip) -> some View {
        let message = AppLocalization.string("Your \(VoiceMessage.durationLabel(clip.duration)) dictation wasn't transcribed. Its recording is saved.", table: .voice)
        return HStack(spacing: 8) {
            Button {
                inbox.setMinimized(clip.id, false)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.badge.exclamationmark")
                        .scaledFont(.caption)
                        .accessibilityHidden(true)
                    Text(AppLocalization.string("Dictation saved · \(VoiceMessage.durationLabel(clip.duration))", table: .voice))
                        .scaledFont(.caption)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(message))
            .accessibilityHint(Text(AppLocalization.string("Shows the whole notice.", table: .voice)))
            if inbox.retrying.contains(clip.id) {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 28, height: 28)
                    .accessibilityLabel(AppLocalization.string("Transcribing"))
            } else {
                Button {
                    onRetry(clip)
                } label: {
                    Text(AppLocalization.string("Retry"))
                        .frame(minHeight: 44)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                }
                .scaledFont(.caption.weight(.semibold))
                .buttonStyle(.borderless)
                .accessibilityValue(Text(message))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .accessibilityIdentifier("composer.undeliveredDictation.minimized.\(clip.id.uuidString)")
    }
}
