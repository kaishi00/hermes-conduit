//
//  PlanLimitsViews.swift
//  Conduit
//
//  A provider's quota drawn whole (Settings > Usage's Provider quota), and
//  the Context sheet's Plan limits (issue 3847): the chat's provider with
//  each window, then every other provider that reports a quota on a line,
//  with All usage opening Settings > Usage. A chat opened in place from
//  another combined dashboard shows its own dashboard's quota.
//

import SwiftUI

/// A provider's quota as Settings > Usage draws it: its logo and name, its
/// rate limit, a bar per window with when it resets, and a pool's accounts.
struct ProviderQuotaDetail: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let quota: ProviderQuota
    /// A caption beside the name ("In this chat").
    var note: String? = nil

    var body: some View {
        // A reset that has passed has rolled over. Draw what's still in
        // force, and redraw at the next reset, so a sheet left open doesn't
        // keep a limit after it lifts.
        let now = Date()
        let pending = quota.pendingResets(after: now)
        if pending.isEmpty {
            detail(at: now)
        } else {
            TimelineView(.explicit(ProviderQuota.timelineDates(from: now, resets: pending))) { context in
                detail(at: context.date)
            }
        }
    }

    @ViewBuilder
    private func detail(at now: Date) -> some View {
        let shown = quota.current(at: now)
        if shown.limit != nil || !shown.windows.isEmpty || !shown.accounts.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ProviderLogoView(slug: shown.slug, title: shown.title)
                    Text(verbatim: shown.title)
                        .scaledFont(.subheadline.weight(.semibold))
                    if let note {
                        Text(verbatim: note)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let limit = shown.limit {
                    limitView(limit)
                }
                ForEach(shown.windows) { window in
                    windowView(window)
                }
                ForEach(Array(shown.accounts.enumerated()), id: \.element.id) { index, account in
                    accountView(account, number: index + 1)
                }
            }
        }
    }

    private func windowView(_ window: QuotaWindow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: window.label)
                    .scaledFont(.footnote)
                Spacer(minLength: 8)
                Text(AppLocalization.string("\(percent(window.usedPercent / 100)) used"))
                    .scaledFont(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: window.fraction)
                .tint(window.fraction >= 1 ? .red : (window.fraction >= 0.8 ? .orange : .conduitAccent))
            if let resetsAt = window.resetsAt {
                Text(AppLocalization.string("Resets \(relative(resetsAt))", table: .settings))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func accountView(_ account: QuotaAccount, number: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: account.label.isEmpty ? AppLocalization.string("Account \(String(number))", table: .settings) : account.label)
                    .scaledFont(.footnote.weight(.medium))
                Spacer(minLength: 8)
                if let state = accountState(account) {
                    Text(state)
                        .scaledFont(.caption)
                        .foregroundStyle(account.state == .limited ? Color.orange : Color.secondary)
                }
            }
            ForEach(account.windows) { window in
                windowView(window)
            }
        }
        .padding(.leading, 8)
    }

    private func accountState(_ account: QuotaAccount) -> String? {
        switch account.state {
        case .ready:
            return nil
        case .limited:
            guard let resetsAt = account.resetsAt else { return AppLocalization.string("Limited") }
            return AppLocalization.string("Limited until \(absolute(resetsAt))", table: .settings)
        case .unknown:
            return account.windows.isEmpty ? AppLocalization.string("Not reported yet", table: .settings) : nil
        case .unavailable:
            return AppLocalization.string("Signed out", table: .settings)
        }
    }

    @ViewBuilder
    private func limitView(_ limit: ProviderRateLimit) -> some View {
        switch limit {
        case .account(let resetsAt):
            Label(
                resetsAt.map { AppLocalization.string("Rate limited until \(absolute($0))", table: .settings) } ?? AppLocalization.string("Rate limited", table: .settings),
                systemImage: "exclamationmark.triangle"
            )
            .scaledFont(.footnote)
            .foregroundStyle(.orange)
        case .models(let models):
            ForEach(models) { model in
                Label(
                    model.resetsAt.map { AppLocalization.string("\(model.model) limited until \(absolute($0))", table: .settings) }
                        ?? AppLocalization.string("\(model.model) limited", table: .settings),
                    systemImage: "exclamationmark.triangle"
                )
                .scaledFont(.footnote)
                .foregroundStyle(.orange)
            }
        }
    }

    private func percent(_ fraction: Double) -> String {
        // A window barely touched reads 0.4%, not 0%.
        let digits = fraction > 0 && fraction < 0.1 ? 0...1 : 0...0
        return fraction.formatted(.percent.precision(.fractionLength(digits)).locale(AppLocalization.formattingLocale))
    }

    private func relative(_ date: Date) -> String {
        date.formatted(.relative(presentation: .named).locale(AppLocalization.formattingLocale))
    }

    private func absolute(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).hour().minute().locale(AppLocalization.formattingLocale))
    }
}

/// The Context sheet's Plan limits: the chat's provider whole, the others a
/// line each as their Model list rows say it, and All usage. Shown only
/// when some provider reports a quota.
struct PlanLimitsSection: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let inUse: ProviderQuota?
    let others: [ProviderQuota]
    /// Settings > Usage is the dashboard on screen's: not offered for a chat
    /// opened in place from another combined dashboard.
    var showsAllUsage = true

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Plan limits"), symbol: "gauge.with.dots.needle.50percent", tint: .conduitAura) {
            if let inUse {
                ProviderQuotaDetail(quota: inUse, note: AppLocalization.string("In this chat", table: .settings))
            }
            otherRows
            if showsAllUsage {
                NavigationLink {
                    UsageSettingsDetail()
                } label: {
                    Text(AppLocalization.string("All usage", table: .settings))
                        .scaledFont(.subheadline)
                }
                .accessibilityIdentifier("context.planLimits.allUsage")
            }
        }
    }

    /// The other providers' lines, redrawn at each of their resets. The
    /// chat's provider has its own timeline inside `ProviderQuotaDetail`.
    @ViewBuilder
    private var otherRows: some View {
        let now = Date()
        let resets = Array(Set(others.flatMap { $0.pendingResets(after: now) })).sorted()
        if resets.isEmpty {
            otherRows(at: now)
        } else {
            TimelineView(.explicit(ProviderQuota.timelineDates(from: now, resets: resets))) { context in
                otherRows(at: context.date)
            }
        }
    }

    private func otherRows(at now: Date) -> some View {
        ForEach(others) { quota in
            HStack(spacing: 8) {
                ProviderLogoView(slug: quota.slug, title: quota.title)
                Text(verbatim: quota.title)
                    .scaledFont(.subheadline)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let summary = quota.summary(at: now) {
                    ProviderQuotaLine(summary: summary, now: now)
                }
            }
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
        }
    }
}
