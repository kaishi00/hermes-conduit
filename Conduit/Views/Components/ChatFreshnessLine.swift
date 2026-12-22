//
//  ChatFreshnessLine.swift
//  Conduit
//
//  A small capsule over the top of the open chat that says whether the
//  rows on screen are the newest Hermes has: "Checking for new messages…"
//  while a saved copy or a read is in flight, a brief "Messages are up to date" once an
//  authoritative read proves it, and "May be out of date" when a read that
//  should have settled it failed. It takes no taps and moves nothing: it
//  floats over the transcript instead of taking room from it.
//
//  What to say comes from ChatFreshness (pure, tested). This view only
//  paces it: a check that finishes at once never flashes, and a
//  confirmation leaves on its own.
//

import SwiftUI

struct ChatFreshnessLine: View {
    /// `ChatFreshness.resolve` over the chat on screen's facts.
    let freshness: ChatFreshness
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: ChatFreshness = .hidden

    /// A check shorter than this never shows: most opens settle inside it.
    static let checkingDelay: Duration = .milliseconds(600)
    static let hideDelay: Duration = .milliseconds(250)

    var body: some View {
        ZStack {
            if shown != .hidden {
                HStack(spacing: 6) {
                    leading(for: shown)
                    Text(text(for: shown))
                        .scaledFont(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
                .padding(.top, 6)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(shown == .checking ? .updatesFrequently : [])
                .accessibilityIdentifier("chat.freshness")
            }
        }
        .allowsHitTesting(false)
        .task(id: freshness) {
            switch freshness {
            case .hidden:
                try? await Task.sleep(for: Self.hideDelay)
                guard !Task.isCancelled else { return }
                show(.hidden)
            case .checking:
                try? await Task.sleep(for: Self.checkingDelay)
                guard !Task.isCancelled else { return }
                show(.checking)
            case .upToDate:
                show(.upToDate)
                try? await Task.sleep(for: .seconds(ChatFreshness.confirmationLinger))
                guard !Task.isCancelled else { return }
                show(.hidden)
            case .mayBeOutOfDate:
                show(.mayBeOutOfDate)
            }
        }
    }

    private func show(_ next: ChatFreshness) {
        guard shown != next else { return }
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { shown = next }
    }

    @ViewBuilder
    private func leading(for state: ChatFreshness) -> some View {
        switch state {
        case .checking:
            ProgressView().controlSize(.mini)
        case .upToDate:
            Image(systemName: "checkmark.circle")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        case .mayBeOutOfDate:
            Image(systemName: "exclamationmark.triangle")
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
        case .hidden:
            EmptyView()
        }
    }

    private func text(for state: ChatFreshness) -> String {
        switch state {
        case .checking: AppLocalization.string("Checking for new messages…")
        case .upToDate: AppLocalization.string("Messages are up to date")
        case .mayBeOutOfDate: AppLocalization.string("Messages may be out of date")
        case .hidden: ""
        }
    }
}
