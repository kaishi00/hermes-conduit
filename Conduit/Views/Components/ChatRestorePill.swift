//
//  ChatRestorePill.swift
//  Conduit
//
//  Over the composer when restoring the open chat failed for now and its
//  rows stayed on screen: the words and a Retry, in place of a red line
//  that left only opening the chat again by hand.
//  When it shows is `AppState.showsChatRestorePill`.
//

import SwiftUI

struct ChatRestorePill: View {
    let retry: @MainActor () -> Void

    private var message: String {
        AppLocalization.string("Couldn’t restore this conversation", table: .chat)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(Color.orange)
                .accessibilityHidden(true)
            Text(message)
                .scaledFont(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Button(action: retry) {
                Text(AppLocalization.string("Retry"))
                    .scaledFont(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.conduitAccent)
            .accessibilityIdentifier("chat.restoreFailed.retry")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .background(.regularMaterial, in: Capsule())
        .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.restoreFailed")
        .onAppear { AccessibilityNotification.Announcement(message).post() }
    }
}
