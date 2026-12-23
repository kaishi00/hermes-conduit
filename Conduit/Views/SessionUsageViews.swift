//
//  SessionUsageViews.swift
//  Conduit
//
//  One chat's tokens and cost (issue 2699): the Usage card the Context
//  sheet shows for the open chat, and Usage Details, the same card for a
//  chat picked from a list's long-press menu.
//

import SwiftUI

/// The Usage card: what Hermes recorded for the chat, its compressions and
/// subagent runs included. A number Hermes didn't report says so rather
/// than showing 0 or $0.00.
struct SessionUsageSection: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// Nil while it loads.
    let readout: SessionUsageReadout?

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Usage", table: .settings), symbol: "dollarsign.circle", tint: .conduitAccent) {
            switch readout {
            case nil:
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Loading…")
                        .foregroundStyle(.secondary)
                }
            case .loaded(let usage):
                // Tiles, the cost tinted so it's found at a glance, as the
                // desktop's Context panel has them (desktop issue 1158).
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], alignment: .leading, spacing: 8) {
                    UsageTile(label: AppLocalization.string("Input"), value: tokens(usage.input))
                    UsageTile(label: AppLocalization.string("Output"), value: tokens(usage.output))
                    if usage.cacheRead > 0 {
                        UsageTile(label: AppLocalization.string("Cache reads", table: .settings), value: tokens(usage.cacheRead))
                    }
                    if usage.cacheWrite > 0 {
                        UsageTile(label: AppLocalization.string("Cache writes", table: .settings), value: tokens(usage.cacheWrite))
                    }
                    if usage.reasoning > 0 {
                        UsageTile(label: AppLocalization.string("Reasoning"), value: tokens(usage.reasoning))
                    }
                    let prompt = usage.input + usage.cacheRead + usage.cacheWrite
                    if prompt > 0, usage.cacheRead > 0 {
                        UsageTile(label: AppLocalization.string("Cache hit", table: .settings), value: percent(usage.cacheRead, of: prompt))
                    }
                    UsageTile(
                        label: usage.costStatus == .estimated
                            ? AppLocalization.string("Estimated cost", table: .settings)
                            : AppLocalization.string("Cost", table: .settings),
                        value: cost(usage),
                        tinted: true
                    )
                    UsageTile(label: AppLocalization.string("API calls", table: .settings), value: count(usage.apiCalls))
                }
                if usage.compressions > 0 || usage.subagentRuns > 0 {
                    caption(AppLocalization.string("Includes the chat's compressions and the agents it started."))
                }
                if let last = usage.lastTurn {
                    lastTurn(last)
                }
            case .nothingYet:
                caption(AppLocalization.string("Nothing has run in this chat yet."))
            case .needsPluginUpdate:
                caption(AppLocalization.string("Update the Conduit plugin on this host to see this chat's tokens and cost."))
            case .unavailable(let reason):
                caption(reason)
            case .failed:
                caption(AppLocalization.string("Couldn't load this chat's usage."))
            }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func cost(_ usage: SessionUsage) -> String {
        switch usage.costStatus {
        case .unknown:
            return AppLocalization.string("Not reported by this host")
        case .included:
            return AppLocalization.string("Included in your plan")
        case .partial:
            guard let sum = usage.costUSD else { return AppLocalization.string("Not reported by this host") }
            let amount = Self.money(sum)
            return AppLocalization.string("At least \(amount)")
        case .actual, .estimated:
            return usage.costUSD.map(Self.money) ?? AppLocalization.string("Not reported by this host")
        }
    }

    private func tokens(_ value: Int) -> String {
        value.formatted(.number.locale(AppLocalization.formattingLocale))
    }

    /// A whole percent, so a cache's hit share reads the same beside either
    /// count.
    private func percent(_ part: Int, of whole: Int) -> String {
        guard let value = LastTurn.percent(part, of: whole) else { return "—" }
        return value.formatted(.number.locale(AppLocalization.formattingLocale)) + "%"
    }

    /// The newest kept turn's figures, each only where the provider measured
    /// it: its speed ("42 tok/s"), the wait for its first token, and what its
    /// prompt came from cache.
    @ViewBuilder
    private func lastTurn(_ last: LastTurn) -> some View {
        DisclosureGroup {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], alignment: .leading, spacing: 8) {
                if let rate = last.tokensPerSecond {
                    UsageTile(label: AppLocalization.string("Reply speed", table: .settings), value: ReplySpeeds.label(rate))
                }
                if let ttft = last.ttftSeconds {
                    UsageTile(label: AppLocalization.string("First token", table: .settings), value: seconds(ttft))
                }
                if let hit = last.cacheHitPercent {
                    UsageTile(label: AppLocalization.string("Cache hit", table: .settings), value: count(hit) + "%")
                }
                if last.cacheRead > 0 {
                    UsageTile(label: AppLocalization.string("Cache reads", table: .settings), value: tokens(last.cacheRead))
                }
                if last.cacheWrite > 0 {
                    UsageTile(label: AppLocalization.string("Cache writes", table: .settings), value: tokens(last.cacheWrite))
                }
                if last.inputReported {
                    UsageTile(label: AppLocalization.string("Input"), value: tokens(last.input))
                }
                if last.output > 0 {
                    UsageTile(label: AppLocalization.string("Output"), value: tokens(last.output))
                }
                if last.reasoning > 0 {
                    UsageTile(label: AppLocalization.string("Reasoning"), value: tokens(last.reasoning))
                }
            }
        } label: {
            Text(AppLocalization.string("Last reply", table: .settings))
                .scaledFont(.footnote.weight(.semibold))
        }
    }

    /// A wait in seconds: "0.4s", "2.5s", whole past ten. Hermes times the
    /// first chunk in seconds; the tile keeps the unit it came in. A measured
    /// wait never reads as none: the shortest shown is 0.001.
    private func seconds(_ measured: Double) -> String {
        let locale = AppLocalization.formattingLocale
        let value = max(measured, 0.001)
        let amount = value < 10
            ? value.formatted(.number.precision(.fractionLength(1...3)).locale(locale))
            : value.formatted(.number.precision(.fractionLength(0)).locale(locale))
        return AppLocalization.string("\(amount) s", table: .settings)
    }

    private func count(_ value: Int) -> String {
        value.formatted(.number.locale(AppLocalization.formattingLocale))
    }

    /// Hermes keeps cost in USD; small sums keep more digits, as Settings >
    /// Usage shows them.
    static func money(_ value: Double) -> String {
        let digits = value > 0 && value < 1 ? 2...4 : 2...2
        return value.formatted(.currency(code: "USD").precision(.fractionLength(digits)).locale(AppLocalization.formattingLocale))
    }
}

/// One of the chat's numbers as a tile: its name over its value.
struct UsageTile: View {
    @Environment(\.colorScheme) private var colorScheme
    let label: String
    let value: String
    var tinted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: label)
                .scaledFont(.caption)
                .foregroundStyle(tinted ? Color.conduitAccent : Color.secondary)
                .lineLimit(2)
            Text(verbatim: value)
                .scaledFont(.subheadline.monospacedDigit().weight(.semibold))
                .foregroundStyle(tinted ? Color.conduitAccent : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .topLeading)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(
            tinted ? Color.conduitAccent.opacity(colorScheme == .dark ? 0.16 : 0.12) : Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .accessibilityElement(children: .combine)
    }
}

/// Usage Details: a listed chat's Usage card, from its long-press menu.
struct SessionUsageSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject var appState: AppState
    let session: SessionSummary
    @State private var readout: SessionUsageReadout?

    var body: some View {
        NavigationStack {
            SettingsDetailContainer(compact: true) {
                SessionUsageSection(readout: readout)
                if case .loaded(let usage) = readout, !usage.model.isEmpty {
                    ConduitSettingsSection(title: session.title, symbol: "bubble.left", tint: .conduitAura) {
                        SettingsMetricRow(label: AppLocalization.string("Model"), value: usage.model, lineLimit: 1)
                    }
                }
            }
            .navigationTitle(Text("Usage Details"))
            .navigationBarTitleDisplayMode(.inline)
        }
        // It covers the open chat wherever it opened, the persistent sidebar
        // column included: what arrives meanwhile hasn't been read, and
        // closing it reads it (#1579).
        .onAppear { appState.sessionUsageSheetsOpen += 1 }
        .onDisappear {
            appState.sessionUsageSheetsOpen = max(0, appState.sessionUsageSheetsOpen - 1)
            if appState.sessionUsageSheetsOpen == 0 { appState.clearShownChatNotifications() }
        }
        .task(id: session.id) {
            readout = nil
            readout = await appState.loadSessionUsage(for: session) ?? .failed
        }
    }
}
