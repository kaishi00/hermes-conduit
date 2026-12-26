//
//  HermesClientTests+Usage.swift
//  ConduitTests
//
//  Settings > Usage (#813): the dashboard's analytics answers and
//  `model.options`' quota rows, in the shapes upstream Hermes sends them.
//

import Foundation
import UIKit
import XCTest
@testable import Conduit

extension HermesClientTests {
    func testQuotaTimelineShowsASingleWindowUntilItsReset() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let reset = now.addingTimeInterval(3600)
        let quota = try XCTUnwrap(ProviderQuota(row: [
            "slug": "openai-codex",
            "usage": ["windows": [[
                "label": "Weekly", "used_percent": 25, "resets_at": reset.ISO8601Format(),
            ]]],
        ]))
        let dates = ProviderQuota.timelineDates(from: now, resets: quota.pendingResets(after: now))
        XCTAssertEqual(dates, [now, reset])
        XCTAssertEqual(quota.current(at: try XCTUnwrap(dates.first)).windows.count, 1)
        XCTAssertNotNil(quota.summary(at: try XCTUnwrap(dates.first)))
        XCTAssertTrue(quota.current(at: try XCTUnwrap(dates.last)).windows.isEmpty)
        XCTAssertNil(quota.summary(at: try XCTUnwrap(dates.last)))
    }

    private static let usageResponse: [String: Any] = [
        "period_days": 7,
        "daily": [[String: Any]]([
            ["day": "2026-10-20", "input_tokens": 1200, "output_tokens": 300, "estimated_cost": 0.02, "actual_cost": 0, "sessions": 2, "api_calls": 5] as [String: Any],
            ["day": "2026-10-18", "input_tokens": 800, "output_tokens": NSNull(), "estimated_cost": 0.01, "sessions": 1, "api_calls": 2] as [String: Any],
            ["day": "2026-10-20", "input_tokens": 9, "output_tokens": 9] as [String: Any],
            ["day": "not a day", "input_tokens": 5] as [String: Any],
        ]),
        "by_model": [
            ["model": "claude-sonnet", "input_tokens": 2000, "output_tokens": 300, "estimated_cost": 0.03, "sessions": 3, "api_calls": 7] as [String: Any],
        ] as [[String: Any]],
        "totals": [
            "total_input": 2000, "total_output": 300, "total_cache_read": 50, "total_reasoning": NSNull(),
            "total_estimated_cost": 0.03, "total_actual_cost": 0, "total_sessions": 3, "total_api_calls": 7,
        ] as [String: Any],
    ]

    func testUsageReportReadsTotalsAndDaysInOrder() {
        let report = UsageReport.parse(usage: Self.usageResponse, models: nil, days: 30)

        XCTAssertEqual(report.days, 7)
        XCTAssertEqual(report.totals.input, 2000)
        XCTAssertEqual(report.totals.output, 300)
        XCTAssertEqual(report.totals.cacheRead, 50)
        XCTAssertEqual(report.totals.reasoning, 0)
        // Input, output and cache reads; reasoning is inside output already.
        XCTAssertEqual(report.totals.allTokens, 2350)
        XCTAssertEqual(report.totals.sessions, 3)
        XCTAssertEqual(report.totals.apiCalls, 7)
        XCTAssertEqual(report.totals.cost, 0.03, accuracy: 0.0001)
        XCTAssertTrue(report.totals.costIsEstimate)
        // The unparseable day is dropped; the rest are oldest first.
        XCTAssertEqual(report.daily.map { UsageReport.dayFormatter.string(from: $0.date) }, ["2026-10-18", "2026-10-20"])
        XCTAssertEqual(report.daily.first?.usage.total, 800)
        // A repeated day keeps its first row, so the chart's ids stay unique.
        XCTAssertEqual(report.daily.last?.usage.total, 1500)
    }

    func testUsageCountsAreCappedSoTheirSumNeverOverflows() {
        let huge: [String: Any] = ["totals": [
            "total_input": Double(Int.max), "total_output": "\(Int.max)", "total_cache_read": 1e300,
        ] as [String: Any]]
        let totals = UsageReport.parse(usage: huge, models: nil, days: 7).totals
        XCTAssertEqual(totals.input, UsageReport.countCap)
        XCTAssertEqual(totals.output, UsageReport.countCap)
        XCTAssertEqual(totals.cacheRead, UsageReport.countCap)
        // Three capped counts add up without trapping.
        XCTAssertEqual(totals.allTokens, UsageReport.countCap * 3)
        XCTAssertEqual(UsageReport.int("-5"), 0)
    }

    func testUsageReportPrefersTheModelsRouteAndFallsBackToByModel() {
        let fallback = UsageReport.parse(usage: Self.usageResponse, models: nil, days: 7)
        XCTAssertEqual(fallback.models.map(\.model), ["claude-sonnet"])
        XCTAssertEqual(fallback.models.first?.provider, "")

        let models: [String: Any] = ["models": [[String: Any]]([
            ["model": "small", "provider": "openrouter", "input_tokens": 10, "output_tokens": 5, "estimated_cost": 0, "actual_cost": 0] as [String: Any],
            ["model": "claude-sonnet", "provider": "anthropic", "input_tokens": 1500, "output_tokens": 200, "estimated_cost": 0.02, "actual_cost": 0.025] as [String: Any],
            ["model": "claude-sonnet", "provider": "anthropic", "input_tokens": 1, "output_tokens": 1] as [String: Any],
            ["model": "  ", "provider": "x", "input_tokens": 99] as [String: Any],
        ])]
        let report = UsageReport.parse(usage: Self.usageResponse, models: models, days: 7)

        // Biggest first, duplicates and nameless rows dropped.
        XCTAssertEqual(report.models.map(\.id), ["anthropic/claude-sonnet", "openrouter/small"])
        XCTAssertEqual(report.models.first?.usage.cost ?? 0, 0.025, accuracy: 0.0001)
        XCTAssertEqual(report.models.first?.usage.costIsEstimate, false)
        // The billed model plus the free one: the whole is billed.
        XCTAssertEqual(report.cost, 0.025, accuracy: 0.0001)
        XCTAssertFalse(report.costIsEstimate)

        // One billed, one estimated: the total is the sum and says it's estimated.
        let mixed = UsageReport.parse(usage: Self.usageResponse, models: ["models": [
            ["model": "billed", "provider": "p", "input_tokens": 10, "estimated_cost": 0.5, "actual_cost": 0.4] as [String: Any],
            ["model": "guessed", "provider": "p", "input_tokens": 5, "estimated_cost": 0.2, "actual_cost": 0] as [String: Any],
        ] as [[String: Any]]], days: 7)
        XCTAssertEqual(mixed.cost, 0.6, accuracy: 0.0001)
        XCTAssertTrue(mixed.costIsEstimate)
    }

    func testUsageReportPathCarriesPeriodAndProfile() {
        // The route the page keeps its answers under, and the profile the request adds.
        XCTAssertEqual(UsageReport.route(UsageReport.usagePath, days: 30), "/api/analytics/usage?days=30")
        XCTAssertEqual(DashboardPath.withProfile(UsageReport.route(UsageReport.usagePath, days: 30), profile: "default"), "/api/analytics/usage?days=30")
        XCTAssertEqual(DashboardPath.withProfile(UsageReport.route(UsageReport.modelsPath, days: 7), profile: "work"), "/api/analytics/models?days=7&profile=work")
    }

    func testProviderQuotaReadsWindowsAccountsAndLimits() {
        let options: [String: Any] = ["providers": [
            ["slug": "openrouter", "name": "OpenRouter"] as [String: Any],
            [
                "slug": "anthropic", "name": "Anthropic",
                "usage": ["windows": [
                    ["label": "Session", "used_percent": 42.5, "resets_at": "2026-10-22T03:00:00.000000+00:00", "scope": "account"] as [String: Any],
                    ["label": "Opus weekly", "used_percent": 130, "resets_at": NSNull(), "scope": "model"] as [String: Any],
                    ["label": "Broken", "used_percent": NSNull()] as [String: Any],
                ] as [[String: Any]]] as [String: Any],
            ] as [String: Any],
            [
                "slug": "openai-codex", "name": "",
                "usage": ["accounts": [
                    ["id": "a1", "label": "Work", "windows": [] as [[String: Any]], "state": "limited", "resets_at": "2026-10-23T00:00:00+00:00"] as [String: Any],
                    ["id": "", "label": "", "windows": [] as [[String: Any]], "state": "something-new"] as [String: Any],
                    ["id": "a1", "label": "Twin", "windows": [] as [[String: Any]], "state": "ready"] as [String: Any],
                    ["id": "account-4", "label": "Shaped like a fallback", "windows": [] as [[String: Any]], "state": "ready"] as [String: Any],
                    ["id": "", "label": "", "windows": [] as [[String: Any]], "state": "ready"] as [String: Any],
                    ["id": "account-6", "label": "", "windows": [] as [[String: Any]], "state": "ready"] as [String: Any],
                    ["id": "account-6", "label": "Repeats its own fallback", "windows": [] as [[String: Any]], "state": "ready"] as [String: Any],
                ] as [[String: Any]]] as [String: Any],
                "limit": ["scope": "models", "models": ["gpt-x": "2026-10-22T05:00:00+00:00"]] as [String: Any],
            ] as [String: Any],
            ["slug": "nous", "name": "Nous", "limit": ["scope": "account"]] as [String: Any],
        ] as [[String: Any]]]

        let quotas = ProviderQuota.list(from: options)

        XCTAssertEqual(quotas.map(\.slug), ["anthropic", "openai-codex", "nous"])
        let anthropic = quotas[0]
        XCTAssertEqual(anthropic.title, "Anthropic")
        XCTAssertEqual(anthropic.windows.map(\.label), ["Session", "Opus weekly"])
        XCTAssertEqual(anthropic.windows[0].fraction, 0.425, accuracy: 0.0001)
        XCTAssertEqual(anthropic.windows[0].resetsAt, ISO8601DateFormatter().date(from: "2026-10-22T03:00:00Z"))
        XCTAssertEqual(anthropic.windows[1].fraction, 1)
        XCTAssertTrue(anthropic.windows[1].modelScoped)
        XCTAssertNil(anthropic.windows[1].resetsAt)

        let codex = quotas[1]
        XCTAssertEqual(codex.title, "openai-codex")
        XCTAssertEqual(codex.accounts.map(\.id), ["a1", "account-1", "account-2", "account-4", "account-4-2", "account-6", "account-6-2"])
        XCTAssertEqual(codex.accounts.map(\.state), [.limited, .unknown, .ready, .ready, .ready, .ready, .ready])
        XCTAssertNotNil(codex.accounts[0].resetsAt)
        guard case .models(let limited) = codex.limit else { return XCTFail("expected a per-model limit") }
        XCTAssertEqual(limited.map(\.model), ["gpt-x"])

        XCTAssertEqual(quotas[2].limit, .account(resetsAt: nil))
    }

    /// A provider's row in the Model lists reads its quota from the same
    /// `model.options` row, in one line: the tightest account-wide window,
    /// a pool's account with the most left, or a limit.
    /// Issue 3847: the Context sheet's Plan limits put the chat's provider
    /// first, list only providers that report a quota, and dot the ring
    /// under a fifth left (orange) or limited (red).
    func testPlanLimitsPutTheChatsProviderFirstAndDotTheRingWhenItRunsLow() throws {
        let quotas = ProviderQuota.list(from: ["providers": [
            ["slug": "openai-codex", "name": "OpenAI Codex", "usage": ["windows": [["label": "Session", "used_percent": 28] as [String: Any]]]] as [String: Any],
            ["slug": "anthropic", "name": "Anthropic", "usage": ["windows": [
                ["label": "Session", "used_percent": 84] as [String: Any],
                ["label": "Weekly", "used_percent": 41] as [String: Any],
            ]]] as [String: Any],
            ["slug": "openrouter", "name": "OpenRouter", "models": ["x"]] as [String: Any],
        ] as [[String: Any]]])

        let plan = ProviderQuota.planLimits(quotas, provider: "Anthropic")
        XCTAssertEqual(plan.inUse?.slug, "anthropic")
        XCTAssertEqual(plan.inUse?.windows.map(\.label), ["Session", "Weekly"])
        XCTAssertEqual(plan.others.map(\.slug), ["openai-codex"])

        // A provider that reports none: nothing in use, every other listed.
        let unreported = ProviderQuota.planLimits(quotas, provider: "openrouter")
        XCTAssertNil(unreported.inUse)
        XCTAssertEqual(unreported.others.map(\.slug), ["openai-codex", "anthropic"])
        XCTAssertNil(ProviderQuota.planLimits(quotas, provider: "").inUse)

        XCTAssertEqual(plan.inUse?.summary?.alert, .low)
        XCTAssertNil(plan.others.first?.summary?.alert)
        XCTAssertEqual(ProviderQuotaSummary(left: nil, resetsAt: nil).alert, .out)
        XCTAssertEqual(ProviderQuotaSummary(left: 0, resetsAt: nil).alert, .out)
        XCTAssertNil(ProviderQuotaSummary(left: 0.2, resetsAt: nil).alert)
    }

    func testAProviderRowCarriesItsQuotaSummary() throws {
        let reset = "2026-10-22T03:00:00+00:00"
        let row: [String: Any] = [
            "slug": "opencode-go", "name": "OpenCode Go", "models": ["glm-5"],
            "usage": ["windows": [
                ["label": "5 hours", "used_percent": 20, "resets_at": reset, "scope": "account"] as [String: Any],
                ["label": "Weekly", "used_percent": 35, "resets_at": "2026-10-25T00:00:00+00:00", "scope": "account"] as [String: Any],
                ["label": "One family", "used_percent": 99, "scope": "model"] as [String: Any],
            ] as [[String: Any]]] as [String: Any],
        ]
        let provider = try XCTUnwrap(ProviderInfo(from: AnyCodable.from(row)))
        // The fixture's resets are in October 2026. Read them as of then, so a
        // later run doesn't treat the window as already rolled over.
        let beforeReset = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-22T01:00:00Z"))
        let summary = try XCTUnwrap(provider.quota?.summary(at: beforeReset))
        XCTAssertEqual(try XCTUnwrap(summary.left), 0.65, accuracy: 0.0001)
        XCTAssertEqual(summary.resetsAt, ISO8601DateFormatter().date(from: "2026-10-25T00:00:00Z"))
        XCTAssertFalse(summary.isLimited)

        // No usage: no quota, as for most API keys.
        XCTAssertNil(ProviderInfo(from: AnyCodable.from(["slug": "zai", "models": ["glm-5"]] as [String: Any]))?.quota)

        // A pool: the usable account with the most left; a limited one is skipped.
        let pool = ProviderQuota(row: ["slug": "openai-codex", "usage": ["accounts": [
            ["id": "a", "state": "limited", "resets_at": reset, "windows": [["label": "Session", "used_percent": 100] as [String: Any]]] as [String: Any],
            ["id": "b", "state": "ready", "windows": [["label": "Session", "used_percent": 70] as [String: Any]]] as [String: Any],
            ["id": "c", "state": "ready", "windows": [["label": "Session", "used_percent": 40] as [String: Any]]] as [String: Any],
        ] as [[String: Any]]] as [String: Any]])
        XCTAssertEqual(try XCTUnwrap(pool?.summary?.left), 0.6, accuracy: 0.0001)

        // Every signed-in account limited: limited until the first frees.
        let spent = ProviderQuota(row: ["slug": "openai-codex", "usage": ["accounts": [
            ["id": "a", "state": "limited", "resets_at": "2026-10-23T00:00:00+00:00"] as [String: Any],
            ["id": "b", "state": "limited", "resets_at": reset] as [String: Any],
            ["id": "c", "state": "unavailable"] as [String: Any],
        ] as [[String: Any]]] as [String: Any]])
        XCTAssertEqual(spent?.summary(at: beforeReset), ProviderQuotaSummary(left: nil, resetsAt: ISO8601DateFormatter().date(from: "2026-10-22T03:00:00Z")))

        // An account-wide rate limit wins over any window.
        let limited = ProviderQuota(row: ["slug": "nous", "limit": ["scope": "account"], "usage": ["windows": [
            ["label": "Month", "used_percent": 10] as [String: Any],
        ]]] as [String: Any])
        XCTAssertEqual(limited?.summary, ProviderQuotaSummary(left: nil, resetsAt: nil))

        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-22T01:00:00Z"))
        // In the app language's own digits and separators.
        let locale = AppLocalization.formattingLocale
        let whole = (1.0).formatted(.percent.precision(.fractionLength(0)).locale(locale))
        let sliver = (0.004).formatted(.percent.precision(.fractionLength(0...1)).locale(locale))
        XCTAssertTrue(ProviderQuotaLine.text(ProviderQuotaSummary(left: 1, resetsAt: nil), now: now).contains(whole))
        XCTAssertTrue(ProviderQuotaLine.text(ProviderQuotaSummary(left: 0.004, resetsAt: nil), now: now).contains(sliver))
        XCTAssertEqual(ProviderQuotaLine.text(ProviderQuotaSummary(left: 0, resetsAt: nil), now: now), AppLocalization.string("Limited"))
    }

    /// A session window and a rate limit whose reset has already passed are
    /// not still in force. The sheet was showing "100% used" and "Rate
    /// limited until Friday" with "resets 13 hours ago" after the window had
    /// rolled over. The weekly window, still ahead, stays. A limit that is
    /// still ahead stays too, and so does one Hermes gave no time for.
    func testAResetThatHasPassedIsNotStillARateLimit() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let past = now.addingTimeInterval(-13 * 3600)
        let future = now.addingTimeInterval(5 * 24 * 3600)
        let session = QuotaWindow(label: "Session", usedPercent: 100, resetsAt: past, modelScoped: false)
        let weekly = QuotaWindow(label: "Weekly", usedPercent: 53, resetsAt: future, modelScoped: false)
        let quota = ProviderQuota(
            slug: "openai-codex", title: "ChatGPT or Codex Subscription",
            windows: [session, weekly], accounts: [], limit: .account(resetsAt: past)
        )

        let live = quota.current(at: now)
        XCTAssertEqual(live.windows.map(\.label), ["Weekly"])
        XCTAssertNil(live.limit)
        let summary = quota.summary(at: now)
        XCTAssertEqual(summary?.left ?? -1, 0.47, accuracy: 0.0001)
        XCTAssertEqual(summary?.resetsAt, future)
        XCTAssertEqual(summary?.isLimited, false)
        XCTAssertNil(summary?.alert)

        // The instant of the reset is already over.
        let atReset = ProviderQuota(
            slug: "openai-codex", title: "Codex",
            windows: [QuotaWindow(label: "Session", usedPercent: 100, resetsAt: now, modelScoped: false)],
            accounts: [], limit: .account(resetsAt: now)
        )
        XCTAssertTrue(atReset.current(at: now).windows.isEmpty)
        XCTAssertNil(atReset.current(at: now).limit)
        XCTAssertNil(atReset.summary(at: now))

        // Still ahead: the limit and a full window both still say limited.
        let active = ProviderQuota(
            slug: "openai-codex", title: "Codex",
            windows: [QuotaWindow(label: "Session", usedPercent: 100, resetsAt: future, modelScoped: false)],
            accounts: [], limit: .account(resetsAt: future)
        )
        XCTAssertEqual(active.current(at: now).limit, .account(resetsAt: future))
        XCTAssertEqual(active.summary(at: now), ProviderQuotaSummary(left: nil, resetsAt: future))
        XCTAssertEqual(active.summary(at: now)?.alert, .out)

        // No reset time: Hermes doesn't know when it lifts, so it stays,
        // including a full window.
        XCTAssertEqual(ProviderRateLimit.account(resetsAt: nil).live(at: now), .account(resetsAt: nil))
        let untimed = ProviderQuota(
            slug: "openai-codex", title: "Codex",
            windows: [QuotaWindow(label: "Session", usedPercent: 100, resetsAt: nil, modelScoped: false)],
            accounts: [], limit: nil
        )
        XCTAssertEqual(untimed.current(at: now).windows.map(\.label), ["Session"])
        XCTAssertEqual(untimed.summary(at: now)?.isLimited, true)

        // A per-model limit drops a model whose reset has passed and keeps
        // one Hermes gave no time for, same as an account limit.
        let models = ProviderRateLimit.models([
            .init(model: "gpt-old", resetsAt: past),
            .init(model: "gpt-new", resetsAt: future),
            .init(model: "gpt-untimed", resetsAt: nil),
        ])
        XCTAssertEqual(models.live(at: now), .models([
            .init(model: "gpt-new", resetsAt: future),
            .init(model: "gpt-untimed", resetsAt: nil),
        ]))

        // A pool account limited only until a time that has passed isn't
        // limited. Its weekly window, still ahead, is what the row says.
        // One whose windows rolled over with it isn't a limit either.
        let pool = ProviderQuota(
            slug: "openai-codex", title: "Codex", windows: [],
            accounts: [
                QuotaAccount(id: "a", label: "Work", windows: [session, weekly], state: .limited, resetsAt: past),
                QuotaAccount(id: "b", label: "Old", windows: [session], state: .limited, resetsAt: past),
            ],
            limit: nil
        )
        let poolLive = pool.current(at: now)
        XCTAssertEqual(poolLive.accounts.map(\.state), [.unknown, .unknown])
        XCTAssertEqual(poolLive.accounts[0].windows.map(\.label), ["Weekly"])
        XCTAssertNil(poolLive.accounts[0].resetsAt)
        XCTAssertTrue(poolLive.accounts[1].windows.isEmpty)
        XCTAssertEqual(pool.summary(at: now)?.left ?? -1, 0.47, accuracy: 0.0001)
        XCTAssertEqual(pool.summary(at: now)?.isLimited, false)
        let spent = ProviderQuota(
            slug: "openai-codex", title: "Codex", windows: [],
            accounts: [QuotaAccount(id: "b", label: "", windows: [session], state: .limited, resetsAt: past)],
            limit: nil
        )
        XCTAssertNil(spent.summary(at: now))
        XCTAssertFalse(spent.current(at: now).accounts.contains { $0.state == .limited })

        // One account still limited, another rolled over with nothing left:
        // the pool stays limited until the one that is still ahead.
        let mixed = ProviderQuota(
            slug: "openai-codex", title: "Codex", windows: [],
            accounts: [
                QuotaAccount(id: "a", label: "Still", windows: [], state: .limited, resetsAt: future),
                QuotaAccount(id: "b", label: "Done", windows: [session], state: .limited, resetsAt: past),
            ],
            limit: nil
        )
        XCTAssertEqual(mixed.summary(at: now), ProviderQuotaSummary(left: nil, resetsAt: future))
        XCTAssertEqual(mixed.summary(at: now)?.alert, .out)
        XCTAssertEqual(mixed.pendingResets(after: now), [future])
    }

    /// Every provider Hermes ships gets its logo by slug, a custom
    /// endpoint by a word in its name, and every logo named is bundled.
    func testProviderLogosMatchSlugsAndNamesAndAreBundled() {
        XCTAssertEqual(ProviderLogo.asset(slug: "openrouter"), "provider-openrouter")
        XCTAssertEqual(ProviderLogo.asset(slug: "OpenCode-Go"), "provider-opencode")
        XCTAssertEqual(ProviderLogo.asset(slug: "kimi-coding-cn"), "provider-kimi")
        XCTAssertEqual(ProviderLogo.asset(slug: "custom:ollama-cloud"), "provider-ollama")
        XCTAssertEqual(ProviderLogo.asset(slug: "lab-vllm", name: "Lab vLLM"), "provider-vllm")
        XCTAssertEqual(ProviderLogo.asset(slug: "together", name: "Together AI"), "provider-together")
        XCTAssertEqual(ProviderLogo.asset(slug: "my-box", name: "LM Studio"), "provider-lmstudio")
        // A host before the models it serves.
        XCTAssertEqual(ProviderLogo.asset(slug: "work", name: "Azure OpenAI"), "provider-azure")
        // Whole words only: "xai" isn't inside another word.
        XCTAssertNil(ProviderLogo.asset(slug: "moa", name: "Mixture of Agents"))
        XCTAssertNil(ProviderLogo.asset(slug: "xiaomi", name: "Xiaomi MiMo"))
        XCTAssertEqual(ProviderLogo.initial("Xiaomi MiMo"), "X")
        XCTAssertEqual(ProviderLogo.initial("  z.ai"), "Z")

        let bundle = Bundle(for: AppState.self)
        let logos = Set(ProviderLogo.bySlug.values).union(ProviderLogo.byWord.map(\.logo))
        for logo in logos.sorted() {
            XCTAssertNotNil(UIImage(named: "provider-" + logo, in: bundle, with: nil), logo)
        }
    }

    // MARK: One chat's usage (issue 2699)

    func testOneChatsUsageReadsThePluginsAnswer() {
        let usage = SessionUsage(response: [
            "input_tokens": 1700, "output_tokens": 170, "cache_read_tokens": 40, "reasoning_tokens": 12,
            "api_call_count": 9, "tool_call_count": 4, "compressions": 2, "subagent_runs": 1,
            "model": "claude-sonnet", "started_at": 1_763_400_000.0, "cost_usd": 0.17, "cost_status": "estimated",
        ])
        XCTAssertEqual(usage.input, 1700)
        XCTAssertEqual(usage.output, 170)
        XCTAssertEqual(usage.cacheRead, 40)
        XCTAssertEqual(usage.apiCalls, 9)
        XCTAssertEqual(usage.compressions, 2)
        XCTAssertEqual(usage.subagentRuns, 1)
        XCTAssertEqual(usage.model, "claude-sonnet")
        XCTAssertEqual(usage.startedAt, Date(timeIntervalSince1970: 1_763_400_000))
        XCTAssertEqual(usage.costStatus, .estimated)
        XCTAssertEqual(usage.costUSD ?? -1, 0.17, accuracy: 0.0001)
    }

    func testOneChatsUsageReadsItsLastTurnAndCacheWrites() {
        let usage = SessionUsage(response: [
            "input_tokens": 1700, "output_tokens": 170, "cache_read_tokens": 3900, "cache_write_tokens": 250,
            "reasoning_tokens": 12, "api_call_count": 9, "cost_status": "unknown",
            "last_turn": [
                "tokens_per_s": 42.5, "ttft_s": 0.4, "input_tokens": 100, "output_tokens": 85,
                "cache_read_tokens": 1900, "cache_write_tokens": 0, "calls": 2,
            ] as [String: Any],
        ])
        XCTAssertEqual(usage.cacheWrite, 250)
        XCTAssertEqual(usage.reasoning, 12)
        let last = usage.lastTurn
        XCTAssertNotNil(last)
        XCTAssertEqual(last?.tokensPerSecond ?? -1, 42.5, accuracy: 0.001)
        XCTAssertEqual(last?.ttftSeconds ?? -1, 0.4, accuracy: 0.001)
        XCTAssertEqual(last?.input, 100)
        XCTAssertEqual(last?.output, 85)
        XCTAssertEqual(last?.cacheHitPercent, 95)
        XCTAssertEqual(LastTurn(response: ["output_tokens": 85])?.output, 85)
        XCTAssertEqual(LastTurn(response: ["reasoning_tokens": 9])?.reasoning, 9)
        XCTAssertEqual(LastTurn(response: ["ttft_s": 0.025])?.ttftSeconds, 0.025)
        XCTAssertEqual(LastTurn(response: ["cache_read_tokens": 6, "cache_write_tokens": 4, "input_tokens": 2])?.cacheHitPercent, 50)
        XCTAssertEqual(LastTurn(response: ["cache_read_tokens": Int.max, "input_tokens": Int.max])?.cacheHitPercent, 50)
        // Half a percent rounds up, for the reply and the session's total.
        XCTAssertEqual(LastTurn(response: ["cache_read_tokens": 23, "input_tokens": 17])?.cacheHitPercent, 58)
        XCTAssertEqual(LastTurn.percent(23, of: 40), 58)
        // A prompt served whole from cache measured an uncached 0; without cache a 0 is a count never kept.
        XCTAssertEqual(LastTurn(response: ["cache_read_tokens": 40, "input_tokens": 0])?.inputReported, true)
        XCTAssertEqual(LastTurn(response: ["output_tokens": 85, "input_tokens": 0])?.inputReported, false)
        XCTAssertEqual(LastTurn.percent(Int.max, of: Int.max), 100)
        XCTAssertNil(LastTurn.percent(1, of: 0))
        XCTAssertNil(LastTurn(response: ["tokens_per_s": true, "ttft_s": -1, "input_tokens": false, "reasoning_tokens": Double.nan]))
        // No kept turn, or nothing measured in it: no last turn to show.
        XCTAssertNil(SessionUsage(response: ["input_tokens": 1]).lastTurn)
        XCTAssertNil(SessionUsage(response: ["last_turn": NSNull()]).lastTurn)
        XCTAssertNil(LastTurn(response: ["tokens_per_s": true, "ttft_s": 0, "input_tokens": 0]))
    }

    func testAnUnpricedChatHasNoCostRatherThanZero() {
        // Hermes stores an unknown price as 0; the status is what says so.
        let unknown = SessionUsage(response: ["input_tokens": 10, "cost_usd": 0, "cost_status": "unknown"])
        XCTAssertEqual(unknown.costStatus, .unknown)
        XCTAssertNil(unknown.costUSD)
        // A status Conduit doesn't know is no price either.
        let strange = SessionUsage(response: ["cost_usd": 1.5, "cost_status": "someday"])
        XCTAssertEqual(strange.costStatus, .unknown)
        XCTAssertNil(strange.costUSD)
        let included = SessionUsage(response: ["cost_usd": 0, "cost_status": "included"])
        XCTAssertEqual(included.costStatus, .included)
        XCTAssertEqual(included.costUSD, 0)
        let partial = SessionUsage(response: ["cost_usd": 0.3, "cost_status": "partial"])
        XCTAssertEqual(partial.costStatus, .partial)
        XCTAssertEqual(partial.costUSD ?? -1, 0.3, accuracy: 0.0001)
    }

    func testOneChatsUsageRouteNamesTheChat() {
        XCTAssertEqual(
            SessionUsage.route(sessionID: "20261118_abc&x"),
            "/api/plugins/conduit_push/sessions/usage?session_id=20261118_abc%26x"
        )
        XCTAssertEqual(
            DashboardPath.withProfile(SessionUsage.route(sessionID: "s1") ?? "", profile: "work"),
            "/api/plugins/conduit_push/sessions/usage?session_id=s1&profile=work"
        )
    }

    func testANewChatsContextBaselineRouteNamesItsModelAndRoute() {
        XCTAssertEqual(ContextBreakdown.baselineRoute(model: "", provider: ""), "/api/plugins/conduit_push/context/baseline")
        XCTAssertEqual(
            DashboardPath.withProfile(ContextBreakdown.baselineRoute(model: "a&b", provider: "anthropic"), profile: "work"),
            "/api/plugins/conduit_push/context/baseline?model=a%26b&provider=anthropic&profile=work"
        )
    }

    func testTheContextBaselineReadsAsABreakdown() {
        let baseline = ContextBreakdown(from: AnyCodable(jsonObject: [
            "categories": [["id": "system_prompt", "label": "System prompt", "tokens": 6400],
                           ["id": "tool_definitions", "label": "Tool definitions", "tokens": 15000]],
            "context_used": 21400, "context_max": 200000, "context_percent": 11, "estimated_total": 21400,
        ] as [String: Any]))
        XCTAssertEqual(baseline.contextMax, 200000)
        XCTAssertEqual(baseline.resolvedUsed, 21400)
        XCTAssertEqual(baseline.categories.map(\.tokens), [6400, 15000])
    }

    func testAUsage404SaysWhichOfItsThreeThingsItIs() {
        let path = DashboardPath.withProfile(SessionUsage.route(sessionID: "s1") ?? "", profile: "work")
        // The notifier's words for a chat with no row.
        XCTAssertEqual(SessionUsageReadout.notFound(detail: "Session not found", path: path), .nothingYet)
        // Hermes' bare refusal for a profile with the plugin off: the remedy names the profile.
        guard case .unavailable(let remedy) = SessionUsageReadout.notFound(
            detail: DashboardTicketBridgeError.pluginRefusedDetail, path: path
        ) else { return XCTFail("a plugin turned off should give its remedy") }
        XCTAssertTrue(remedy.contains("work"))
        // The framework's bare Not Found: no such route on that host.
        XCTAssertEqual(SessionUsageReadout.notFound(detail: "Not Found", path: path), .needsPluginUpdate)
    }
}
