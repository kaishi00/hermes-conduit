//
//  DictationCorrectionOfferNotice.swift
//  Conduit
//
//  "Remember for dictation? zt-111-3a → ZD-111-3A", above a chat's or a
//  group room's composer: the corrections the message just sent made to
//  what was dictated (DictationCorrectionLearner, issue 4858). Nothing is
//  kept without Remember; it goes by itself after a while, and with the
//  next message.
//

import SwiftUI

struct DictationCorrectionOfferNotice: View {
    @Binding var offer: [DictationCorrection]

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "text.badge.checkmark")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(AppLocalization.string("Remember for dictation?", table: .voice))
                    .scaledFont(.caption.weight(.semibold))
                Text(verbatim: offer.map { "\($0.heard) → \($0.written)" }.joined(separator: ", "))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button(AppLocalization.string("Remember", table: .voice)) {
                for pair in offer { DictationVocabularyStore.shared.learn(pair) }
                offer = []
                Haptics.light()
            }
            .scaledFont(.caption.weight(.semibold))
            .accessibilityIdentifier("composer.rememberCorrection")
            Button {
                offer = []
            } label: {
                Image(systemName: "xmark")
                    .scaledFont(.caption.weight(.semibold))
                    .frame(minWidth: 28, minHeight: 28)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel(AppLocalization.string("Not now"))
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 2)
        .accessibilityElement(children: .contain)
        .task(id: offer) {
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            offer = []
        }
    }
}
