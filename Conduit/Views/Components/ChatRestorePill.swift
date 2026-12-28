//
//  ChatRestorePill.swift
//  Conduit
//
//  Over the composer when restoring the open chat failed for now and its
//  rows stayed on screen: the words and a Retry, in place of a red line
//  that left only opening the chat again by hand.
//  When it shows is `AppState.showsChatRestorePill`. A chat whose newest
//  messages couldn't be read says that in the same pill (ChatUpdateFailure).
//

import SwiftUI

struct ChatRestorePill: View {
    var message = AppLocalization.string("Couldn’t restore this conversation", table: .chat)
    /// Its Retry is reading now: the button stays, and waits.
    var isRetrying = false
    var identifier = "chat.restoreFailed"
    let retry: @MainActor () -> Void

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
            Button {
                if !isRetrying { retry() }
            } label: {
                Text(AppLocalization.string("Retry"))
                    .scaledFont(.caption.weight(.semibold))
                    .opacity(isRetrying ? 0 : 1)
                    .overlay {
                        if isRetrying { ProgressView().controlSize(.small).accessibilityHidden(true) }
                    }
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.conduitAccent)
            .accessibilityValue(Text(verbatim: isRetrying ? ChatUpdateMark.spoken : ""))
            .accessibilityIdentifier("\(identifier).retry")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .background(.regularMaterial, in: Capsule())
        .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
        .onAppear { AccessibilityNotification.Announcement(message).post() }
    }
}
