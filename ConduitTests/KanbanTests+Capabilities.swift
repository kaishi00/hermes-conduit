import XCTest
@testable import Conduit

/// Settings > Skills & tools' four tabs: the orderings, groupings and decoders
/// behind Skills, Tools, Connectors and Plugins, and the store's profile
/// scoping. An extension of KanbanTests (which already covers the screen's
/// load policy) so the test plan gains no class.
extension KanbanTests {
    // MARK: Skills

    func testCapabilitySkillsSortByUseThenName() {
        let skills = [
            CapabilitySkill(name: "beta", enabled: true, usage: 2),
            CapabilitySkill(name: "Alpha", enabled: true, usage: 2),
            CapabilitySkill(name: "gamma", enabled: false, usage: 9),
            CapabilitySkill(name: "delta", enabled: true),
        ]
        XCTAssertEqual(
            CapabilitySkillOrdering.sorted(skills, mostUsedFirst: true).map(\.name),
            ["gamma", "Alpha", "beta", "delta"]
        )
        XCTAssertEqual(
            CapabilitySkillOrdering.sorted(skills, mostUsedFirst: false).map(\.name),
            ["delta", "Alpha", "beta", "gamma"]
        )
        // Skills hold the order they first showed, as Tools does: delta
        // used more since moves no row, and a new skill follows.
        let newer = skills.map { skill in
            CapabilitySkill(name: skill.name, enabled: skill.enabled, usage: skill.name == "delta" ? 50 : skill.usage)
        } + [CapabilitySkill(name: "epsilon", enabled: true, usage: 99)]
        XCTAssertEqual(
            CapabilityHeldOrder.holding(
                CapabilitySkillOrdering.sorted(newer, mostUsedFirst: true),
                name: \.name,
                shownOrder: ["gamma", "Alpha", "beta", "delta"]
            ).map(\.name),
            ["gamma", "Alpha", "beta", "delta", "epsilon"]
        )
        // As the tab does: the hold is taken over every skill, then the
        // search filters, so clearing it puts rows back in held places.
        let searched = CapabilityHeldOrder.holding(
            CapabilitySkillOrdering.sorted(newer, mostUsedFirst: true)
                .filter { CapabilitySkillOrdering.matches($0, query: "a") },
            name: \.name,
            shownOrder: ["gamma", "Alpha", "beta", "delta", "epsilon"]
        ).map(\.name)
        XCTAssertEqual(searched, ["gamma", "Alpha", "beta", "delta"])
    }

    func testCapabilityOfficialSkillsLeaveOutInstalledAndMatchTags() {
        let catalog = [
            OfficialSkill(name: "pdf-tools", identifier: "official/pdf-tools", tags: ["documents"]),
            OfficialSkill(name: "arxiv", identifier: "official/arxiv", category: "research"),
            OfficialSkill(name: "maps", identifier: "official/maps", installed: true),
            OfficialSkill(name: "notes", identifier: "official/notes"),
        ]
        XCTAssertEqual(
            CapabilitySkillOrdering.available(catalog, installedNames: ["notes"], query: "").map(\.name),
            ["arxiv", "pdf-tools"]
        )
        XCTAssertEqual(
            CapabilitySkillOrdering.available(catalog, installedNames: [], query: "DOCUMENT").map(\.name),
            ["pdf-tools"]
        )
        XCTAssertNil(OfficialSkill(["identifier": "x"]))
        XCTAssertEqual(OfficialSkill(["name": "solo"])?.identifier, "solo")
        XCTAssertEqual(CapabilitySkillOrdering.prettyCategory("software_development"), "Software Development")
        XCTAssertEqual(CapabilitySkillOrdering.prettyCategory(nil), "General")
        XCTAssertEqual(CapabilitySkillOrdering.prettyCategory("autonomous-ai-agents"), "Autonomous AI Agents")
        XCTAssertEqual(CapabilitySkillOrdering.prettyCategory("mcp"), "MCP")
        let available = CapabilitySkillOrdering.available(catalog, installedNames: [], query: "")
        XCTAssertEqual(CapabilitySkillOrdering.categories(available), ["general", "research"])
        XCTAssertEqual(
            CapabilitySkillOrdering.grouped(available, category: nil).map { "\($0.category): \($0.skills.map(\.name))" },
            ["general: [\"notes\", \"pdf-tools\"]", "research: [\"arxiv\"]"],
            "Categories A-Z by their shown name, each one's skills A-Z"
        )
        XCTAssertEqual(CapabilitySkillOrdering.grouped(available, category: "research").map(\.category), ["research"])
        XCTAssertEqual(CapabilitySkillOrdering.categories([], keeping: "research"), ["research"], "a picked category stays in the menu")
    }

    func testCapabilitySkillFrontmatterKeepsTopLevelFields() {
        let text = """
        ---
        name: arxiv
        description: "Search papers"
        version: 1.2
        metadata:
          hermes:
            tags: [research]
        ---

        # arXiv

        Use the API.
        """
        let parsed = SkillFrontmatter.parse(text)
        XCTAssertEqual(parsed.fields.map(\.key), ["name", "description", "version"])
        XCTAssertEqual(parsed.fields.map(\.value), ["arxiv", "Search papers", "1.2"])
        XCTAssertEqual(parsed.body, "# arXiv\n\nUse the API.")

        let plain = SkillFrontmatter.parse("Just a body\n")
        XCTAssertTrue(plain.fields.isEmpty)
        XCTAssertEqual(plain.body, "Just a body")
    }

    // MARK: Tools

    func testCapabilityToolsetsHidePlumbingAndSortByCalls() {
        let web = CapabilityToolset(name: "web", enabled: true, label: "🔍 Web Search", tools: ["web_search", "web_extract"])
        let terminal = CapabilityToolset(name: "terminal", enabled: true, label: "Terminal", tools: ["terminal"])
        let browser = CapabilityToolset(name: "browser_use", enabled: false, tools: ["browser_navigate"])
        let discord = CapabilityToolset(name: "discord", enabled: true, tools: ["send"])

        XCTAssertFalse(CapabilityToolsetOrdering.isVisible(discord))
        XCTAssertTrue(CapabilityToolsetOrdering.isVisible(web))
        XCTAssertEqual(CapabilityToolsetOrdering.label(web), "Web Search")
        XCTAssertEqual(CapabilityToolsetOrdering.label(browser), "Browser Use")

        let counts = CapabilityToolsetOrdering.toolCallCounts(from: [
            "tools": [
                ["tool": "web_search", "count": 3],
                ["tool": "web_extract", "count": 2],
                ["tool": "terminal", "count": 40],
                ["tool": "broken"],
            ],
        ])
        XCTAssertEqual(counts, ["web_search": 3, "web_extract": 2, "terminal": 40])
        XCTAssertEqual(CapabilityToolsetOrdering.calls(web, counts: counts), 5)
        XCTAssertEqual(
            CapabilityToolsetOrdering.sorted([web, browser, terminal], counts: counts, mostUsedFirst: true).map(\.name),
            ["terminal", "web", "browser_use"]
        )
        XCTAssertEqual(
            CapabilityToolsetOrdering.sorted([web, browser, terminal], counts: counts, mostUsedFirst: false).map(\.name),
            ["browser_use", "web", "terminal"]
        )
        // The list holds the order it first showed: newer counts that would
        // put web first move nothing, and a toolset it didn't show follows.
        let newer = ["web_search": 90, "terminal": 40]
        XCTAssertEqual(
            CapabilityToolsetOrdering.holding(
                CapabilityToolsetOrdering.sorted([web, browser], counts: newer, mostUsedFirst: true),
                shownOrder: ["terminal", "browser_use", "web"]
            ).map(\.name),
            ["browser_use", "web"]
        )
        XCTAssertEqual(
            CapabilityToolsetOrdering.holding(
                CapabilityToolsetOrdering.sorted([web, browser, terminal], counts: newer, mostUsedFirst: true),
                shownOrder: ["browser_use", "terminal"]
            ).map(\.name),
            ["browser_use", "terminal", "web"]
        )
        XCTAssertEqual(
            CapabilityToolsetOrdering.holding([web, terminal], shownOrder: []).map(\.name),
            ["web", "terminal"]
        )
        // The hold is taken before the search: rows a search hid come back
        // in their held places once it's cleared, and a toolset that
        // arrives later is added at the end.
        XCTAssertEqual(
            CapabilityHeldOrder.extending(["browser_use"], with: ["terminal", "browser_use", "web"]),
            ["browser_use", "terminal", "web"]
        )
        XCTAssertEqual(CapabilityHeldOrder.extending([], with: ["web", "terminal"]), ["web", "terminal"])
        XCTAssertEqual(
            CapabilityHeldOrder.extending(["web", "terminal", "browser_use"], with: ["web", "browser_use"]),
            ["web", "browser_use"],
            "a toolset that leaves the list leaves the hold, so it comes back at the end"
        )
        XCTAssertEqual(
            CapabilityHeldOrder.holding(
                CapabilityToolsetOrdering.sorted([web, browser, terminal], counts: newer, mostUsedFirst: true),
                name: \.name,
                shownOrder: ["web", "terminal", "browser_use"]
            ).filter { CapabilityToolsetOrdering.matches($0, query: "_") }.map(\.name),
            ["web", "browser_use"],
            "a search hides rows without moving the rest out of their held order"
        )
        XCTAssertTrue(CapabilityToolsetOrdering.matches(web, query: "extract"))
        XCTAssertFalse(CapabilityToolsetOrdering.matches(terminal, query: "extract"))
    }

    func testCapabilityToolsetConfigTellsManagedFromOwnKeyWebBackends() {
        let config = ToolsetConfig([
            "has_category": true,
            "active_search_backend": "firecrawl",
            "active_extract_backend": "firecrawl",
            "search_via_nous": true,
            "extract_via_nous": false,
            "providers": [
                [
                    "name": "Nous Subscription",
                    "managed_nous_feature": "web",
                    "web_backend": "firecrawl",
                    "capabilities": ["search", "extract"],
                    "status": "ready",
                ],
                [
                    "name": "Firecrawl",
                    "web_backend": "firecrawl",
                    "capabilities": ["search", "extract"],
                    "status": "needs_keys",
                    "env_vars": [["key": "FIRECRAWL_API_KEY", "prompt": "", "is_set": false]],
                ],
            ],
        ])
        XCTAssertEqual(config.providers.count, 2)
        let managed = config.providers[0]
        let ownKey = config.providers[1]
        XCTAssertTrue(config.serves("search", provider: managed))
        XCTAssertFalse(config.serves("search", provider: ownKey))
        XCTAssertFalse(config.serves("extract", provider: managed))
        XCTAssertTrue(config.serves("extract", provider: ownKey))
        XCTAssertEqual(ownKey.envVars.first?.prompt, "FIRECRAWL_API_KEY")

        let backends = TerminalBackendOption.list(from: [
            "backends": [
                ["name": "local", "label": "Local", "active": true, "status": "ready"],
                ["name": "docker", "label": "", "status": "needs_setup", "detail": ""],
            ],
        ])
        XCTAssertEqual(backends.map(\.label), ["Local", "docker"])
        XCTAssertNil(backends[1].detail)
    }

    // MARK: Connectors

    func testCapabilityConnectorStateReadsAuthErrorsAsSignIn() {
        let server = ConnectorServer.list(from: [
            "servers": [["name": "linear", "transport": "http", "url": "https://mcp.linear.app/sse", "enabled": true]],
        ])[0]
        XCTAssertTrue(server.canSignIn)
        XCTAssertEqual(ConnectorState.of(server, probe: nil, probing: false), .unknown)
        XCTAssertEqual(ConnectorState.of(server, probe: nil, probing: true), .checking)
        XCTAssertEqual(
            ConnectorState.of(server, probe: ConnectorProbe(["ok": true, "tools": [["name": "a"], ["name": "b"]]]), probing: false),
            .on(tools: 2)
        )
        XCTAssertEqual(ConnectorState.of(server, probe: ConnectorProbe(failure: "HTTP 401 Unauthorized"), probing: false), .needsSignIn)
        XCTAssertEqual(ConnectorState.of(server, probe: ConnectorProbe(failure: "connection refused"), probing: false), .failed("connection refused"))

        var off = server
        off.enabled = false
        XCTAssertEqual(ConnectorState.of(off, probe: ConnectorProbe(failure: "x"), probing: true), .off)

        let header = ConnectorServer.list(from: [
            "servers": [["name": "gh", "transport": "http", "url": "https://x", "auth": "header"]],
        ])[0]
        XCTAssertFalse(header.canSignIn)
        let fromPlugin = ConnectorServer.list(from: [
            "servers": [["name": "p", "transport": "http", "url": "https://x", "source": "plugin", "plugin": "acme"]],
        ])[0]
        XCTAssertEqual(fromPlugin.plugin, "acme")
        XCTAssertFalse(fromPlugin.canSignIn)
    }

    func testCapabilityConnectorGroupsPutBrokenFirstAndHideInstalledCatalog() {
        let servers = ConnectorServer.list(from: [
            "servers": [
                ["name": "zeta", "transport": "stdio", "command": "npx", "enabled": true],
                ["name": "alpha", "transport": "http", "url": "https://a", "enabled": true],
                ["name": "mid", "transport": "http", "url": "https://m", "enabled": true],
                ["name": "sleepy", "transport": "stdio", "command": "uvx", "enabled": false],
            ],
        ])
        let catalog = ConnectorCatalogEntry.list(from: [
            "entries": [
                ["name": "zeta", "description": "configured already"],
                ["name": "notion", "description": "Pages", "auth_type": "oauth"],
                ["name": "github", "description": "Repos", "installed": true],
                ["name": "brave", "description": "Search", "required_env": [["name": "BRAVE_API_KEY", "prompt": ""]]],
            ],
        ])
        let states: [String: ConnectorState] = [
            "zeta": .on(tools: 3),
            "alpha": .needsSignIn,
            "mid": .failed("boom"),
            "sleepy": .off,
        ]
        let groups = ConnectorGrouping.groups(servers: servers, catalog: catalog, states: states, query: "")
        XCTAssertEqual(groups.connected.map(\.name), ["mid", "alpha", "zeta"])
        XCTAssertEqual(groups.available.map(\.name), ["brave", "notion"])
        XCTAssertEqual(groups.off.map(\.name), ["sleepy"])
        XCTAssertEqual(catalog.first { $0.name == "brave" }?.requiredEnv.first?.prompt, "BRAVE_API_KEY")

        let searched = ConnectorGrouping.groups(servers: servers, catalog: catalog, states: states, query: "uvx")
        XCTAssertTrue(searched.connected.isEmpty)
        XCTAssertEqual(searched.off.map(\.name), ["sleepy"])
        XCTAssertTrue(searched.available.isEmpty)
    }

    // MARK: Plugins

    func testCapabilityAgentPluginsListAsDesktopDoes() {
        let plugins = AgentPluginRow.list(from: [
            "plugins": [
                ["name": "spotify", "source": "bundled", "runtime_status": "enabled"],
                ["name": "disk-cleanup", "source": "bundled", "runtime_status": "disabled"],
                ["name": "model-providers/openrouter", "source": "user"],
                ["name": "Weather", "source": "git", "runtime_status": "enabled", "can_remove": true,
                 "path": "/home/me/.hermes/plugins/hermes-weather"],
            ],
        ])
        XCTAssertEqual(plugins.map(\.name), ["disk-cleanup", "Weather"])
        let weather = plugins[1]
        XCTAssertTrue(weather.isEnabled)
        XCTAssertTrue(weather.canUpdate)
        XCTAssertEqual(weather.folderName, "hermes-weather")
        XCTAssertFalse(plugins[0].canUpdate)
        XCTAssertEqual(plugins[0].folderName, "disk-cleanup")

        let catalog = PluginCatalogEntry.list(from: [
            "entries": [
                ["name": "hermes-weather", "title": "Weather", "tier": "official", "installed": true, "update_available": true],
                ["name": "other", "installed": false],
            ],
        ])
        XCTAssertEqual(PluginCatalogEntry.entry(for: weather, in: catalog)?.name, "hermes-weather")
        XCTAssertEqual(catalog[1].displayName, "other")
        XCTAssertEqual(catalog[1].tier, "community")
    }

    // MARK: Search

    func testCapabilitySearchCountsEachTabAsItLists() {
        var sources = CapabilitySearchCounts.Sources()
        sources.skills = [
            CapabilitySkill(name: "weather-brief", enabled: true),
            CapabilitySkill(name: "notes", description: "Weather notes", enabled: false),
            CapabilitySkill(name: "maps", enabled: true),
        ]
        sources.officialSkills = [
            OfficialSkill(name: "weather-radar", identifier: "official/weather-radar"),
            OfficialSkill(name: "weather-brief", identifier: "official/weather-brief"),
        ]
        sources.toolsets = [
            CapabilityToolset(name: "weather", enabled: true),
            CapabilityToolset(name: "discord", description: "weather bot", enabled: true),
        ]
        sources.servers = ConnectorServer.list(from: [
            "servers": [["name": "weather-mcp", "transport": "http", "url": "https://w", "enabled": false]],
        ])
        sources.connectorCatalog = ConnectorCatalogEntry.list(from: [
            "entries": [["name": "notion", "description": "Pages"]],
        ])
        sources.plugins = AgentPluginRow.list(from: [
            "plugins": [["name": "Weather", "source": "git", "runtime_status": "enabled"]],
        ])
        sources.pluginCatalog = PluginCatalogEntry.list(from: [
            "entries": [
                ["name": "hermes-weather", "title": "Weather", "installed": true],
                ["name": "weather-alerts", "installed": false],
            ],
        ])

        XCTAssertEqual(CapabilitySearchCounts.counts(query: "", in: sources), [:])
        // A catalog skill already installed counts once; hidden toolsets not at all.
        XCTAssertEqual(
            CapabilitySearchCounts.counts(query: "weather", in: sources),
            [.skills: 3, .tools: 1, .connectors: 1, .plugins: 2]
        )
        XCTAssertEqual(
            CapabilitySearchCounts.counts(query: "pages", in: sources),
            [.skills: 0, .tools: 0, .connectors: 1, .plugins: 0]
        )
    }

    func testCapabilityListMemoRecomputesOnlyWhenItsInputChanges() {
        let memo = CapabilityListMemo<[String], [String]>()
        var runs = 0
        let sort: ([String]) -> [String] = { runs += 1; return $0.sorted() }
        XCTAssertEqual(memo.value(for: ["b", "a"], sort), ["a", "b"])
        XCTAssertEqual(memo.value(for: ["b", "a"], sort), ["a", "b"])
        XCTAssertEqual(runs, 1)
        XCTAssertEqual(memo.value(for: ["c", "a"], sort), ["a", "c"])
        XCTAssertEqual(runs, 2)
    }

    func testCapabilityActionStatusNamesTheLastLogLine() {
        let failed = HermesActionStatus(["running": false, "exit_code": 1, "lines": ["Fetching…", "Error: scan blocked it", "", "=== exit 1 ==="]])
        XCTAssertFalse(failed.succeeded)
        XCTAssertEqual(failed.failureReason, "Error: scan blocked it")
        XCTAssertTrue(HermesActionStatus(["running": false, "exit_code": 0]).succeeded)
        XCTAssertFalse(HermesActionStatus(["running": true]).succeeded)
    }

    // MARK: Switches

    /// Flips one switch through `writes`, as the row does: shown at once,
    /// put back when the outcome says so.
    @MainActor
    private final class SwitchHarness {
        let writes = CapabilityToggleWrites()
        var row: Bool
        var sent: [Bool] = []
        var inFlight = 0
        var overlapped = false
        var held: [CheckedContinuation<Void, Never>] = []
        var outcomes: [Bool: CapabilityToggleWrites.Outcome] = [:]
        /// Outcomes that would show "Could not update" to the user.
        var failuresReported = 0
        /// The values kept for Capabilities to open on, in turn: AppState
        /// keeps a flip once Hermes took it.
        var kept: [Bool] = []
        private var running = 0

        init(row: Bool) { self.row = row }

        func flip(_ enabled: Bool, fails: Bool) async {
            let current = row
            row = enabled
            running += 1
            Task {
                let outcome = await writes.send("default|skill|notes", enabled: enabled, current: current) {
                    self.inFlight += 1
                    self.overlapped = self.overlapped || self.inFlight > 1
                    defer { self.inFlight -= 1 }
                    self.sent.append(enabled)
                    await withCheckedContinuation { self.held.append($0) }
                    if fails { throw URLError(.timedOut) }
                }
                if let restore = outcome.restore { row = restore }
                if outcome.error != nil { failuresReported += 1 }
                if outcome.taken { kept.append(enabled) }
                running -= 1
            }
            for _ in 0..<10 { await Task.yield() }
        }

        /// Hermes answers the newest write it holds first.
        func answerAll() async {
            while running > 0 {
                if !held.isEmpty { held.removeLast().resume() }
                await Task.yield()
            }
        }
    }

    func testCapabilitySwitchesReachHermesInOrderAndAnOldFailureDoesntUndoANewerFlip() async {
        // On (fails), off, on: Hermes ends on, and so does the row.
        let harness = SwitchHarness(row: false)
        await harness.flip(true, fails: true)
        await harness.flip(false, fails: false)
        await harness.flip(true, fails: false)
        await harness.answerAll()

        XCTAssertFalse(harness.overlapped, "one switch reaches Hermes at a time")
        XCTAssertEqual(harness.sent, [true, false, true], "in the order flipped")
        XCTAssertTrue(harness.row, "the first flip's failure came last but a newer flip replaced it")
        XCTAssertEqual(harness.kept, [false, true], "the refused flip is never kept, though a newer one replaced it")
    }

    func testAFailedCapabilitySwitchGoesBackToWhatHermesLastConfirmed() async {
        // On and off both fail: Hermes still has it off.
        let harness = SwitchHarness(row: false)
        await harness.flip(true, fails: true)
        await harness.flip(false, fails: true)
        await harness.answerAll()

        XCTAssertFalse(harness.row)
        XCTAssertEqual(harness.kept, [], "nothing Hermes refused is kept")

        // On succeeds, off fails: Hermes has it on.
        let confirmed = SwitchHarness(row: false)
        await confirmed.flip(true, fails: false)
        await confirmed.flip(false, fails: true)
        await confirmed.answerAll()

        XCTAssertTrue(confirmed.row)
        XCTAssertEqual(confirmed.kept, [true])
    }

    func testAFailedCapabilitySwitchANewerFlipReplacedSaysNothingFailed() async {
        // On fails, then off is saved: off stands, and no banner says the
        // switch couldn't be updated.
        let harness = SwitchHarness(row: false)
        await harness.flip(true, fails: true)
        await harness.flip(false, fails: false)
        await harness.answerAll()

        XCTAssertFalse(harness.row)
        XCTAssertEqual(harness.failuresReported, 0, "the newer flip decides, and it went through")

        // The newest flip failing still says so.
        let newest = SwitchHarness(row: false)
        await newest.flip(true, fails: false)
        await newest.flip(false, fails: true)
        await newest.answerAll()

        XCTAssertEqual(newest.failuresReported, 1)
    }

    // MARK: Store

    func testCapabilitiesStoreScopesReadsToTheActiveProfile() async {
        let requester = CapabilityMockRequester(responses: [
            "/api/mcp/servers": ["servers": [["name": "linear", "transport": "http", "url": "https://l", "enabled": false]]],
            "/api/mcp/catalog": ["entries": [["name": "notion"]]],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        await store.loadConnectors()

        XCTAssertEqual(Set(requester.calls.map(\.path)), ["/api/mcp/servers?profile=work", "/api/mcp/catalog?profile=work"])
        XCTAssertEqual(store.servers.map(\.name), ["linear"])
        XCTAssertEqual(store.connectorCatalog.map(\.name), ["notion"])
        XCTAssertTrue(store.connectorsLoaded)
        XCTAssertNil(store.connectorsError)

        // A switch drops what the old profile loaded.
        store.configure(requester: requester, profile: "default")
        XCTAssertTrue(store.servers.isEmpty)
        XCTAssertFalse(store.connectorsLoaded)
        requester.calls.removeAll()
        await store.loadConnectors()
        XCTAssertEqual(Set(requester.calls.map(\.path)), ["/api/mcp/servers", "/api/mcp/catalog"])
    }

    func testCapabilitiesStoreReportsReadFailuresAndPluginRestarts() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [["name": "Weather", "source": "git", "runtime_status": "disabled"]]],
            "/api/dashboard/plugins/catalog": ["entries": [[String: Any]]()],
            "plugins.manage toggle": ["ok": true, "restart_required": true],
        ])
        let store = CapabilitiesStore()
        await store.loadConnectors()
        XCTAssertNotNil(store.connectorsError, "an unconfigured store has no dashboard to read")

        store.configure(requester: requester, profile: "default", plugins: requester.manage)
        await store.loadPlugins()
        XCTAssertEqual(store.plugins.map(\.name), ["Weather"])
        XCTAssertFalse(store.pluginsNeedRestart)

        try await store.setPluginEnabled(store.plugins[0], enabled: true)
        XCTAssertTrue(store.plugins[0].isEnabled)
        XCTAssertTrue(store.pluginsNeedRestart)
        let toggle = try XCTUnwrap(requester.calls.last)
        XCTAssertEqual(toggle.path, "plugins.manage toggle")
        XCTAssertEqual(toggle.body?["key"] as? String, "Weather")
        XCTAssertEqual(toggle.body?["enable"] as? Bool, true)
        XCTAssertEqual(toggle.body?["profile"] as? String, "default")
        XCTAssertTrue(store.pluginBusy.isEmpty)
    }

    func testInstalledPluginsShowBeforeTheCatalogAnswers() async {
        let requester = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [["name": "Weather", "source": "git", "runtime_status": "enabled"]]],
            "/api/dashboard/plugins/catalog": ["entries": [["name": "Maps"]]],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        var held: CheckedContinuation<Void, Never>?
        requester.beforeAnswering = { path in
            guard path == "/api/dashboard/plugins/catalog", held == nil else { return }
            await withCheckedContinuation { held = $0 }
        }
        let load = Task { await store.loadPlugins() }
        let deadline = Date().addingTimeInterval(5)
        while held == nil || store.plugins.isEmpty {
            guard Date() < deadline else {
                held?.resume()
                load.cancel()
                return XCTFail("the installed list waited on the catalog")
            }
            await Task.yield()
        }
        XCTAssertEqual(store.plugins.map(\.name), ["Weather"], "the installed list doesn't wait on the catalog")
        XCTAssertTrue(store.pluginsLoaded)
        XCTAssertTrue(store.pluginCatalogLoading)
        held?.resume()
        await load.value
        XCTAssertEqual(store.pluginCatalog.map(\.name), ["Maps"])
        XCTAssertFalse(store.pluginCatalogLoading)
    }

    /// The catalog comes from the Conduit plugin's kept copy when it has one
    /// (notifier#1166), and the phone keeps a copy of it small enough to
    /// keep: what the list's cards draw.
    func testThePluginCatalogReadsThePluginsCopyAndKeepsWhatTheCardsDraw() async throws {
        let long = String(repeating: "a", count: 400)
        let requester = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [[String: Any]]()],
            CapabilitiesStore.KeptRoute.keptPluginCatalog: ["entries": [[
                "name": "maps", "title": "Maps", "description": long, "tier": "verified", "installed": false,
                "maintainer": "nous", "screenshots": ["https://raw.githubusercontent.com/x/y/shot.png"],
                "known_issues": ["slow"], "capabilities": ["provides_tools": ["route"]],
            ]], "generated_at": "2026-11-29T00:00:00Z"],
        ])
        let dashboardKept = KeptCapabilityAnswers()
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default", answers: KeptCapabilityAnswers().answers, dashboardAnswers: dashboardKept.answers)
        await store.loadPlugins()

        XCTAssertFalse(requester.calls.contains { $0.path == "/api/dashboard/plugins/catalog" }, "Hermes' own route isn't read")
        let shown = try XCTUnwrap(store.pluginCatalog.first)
        XCTAssertEqual(shown.description, long, "the catalog shown is the whole answer")
        XCTAssertEqual(shown.tools, ["route"])
        let kept = try XCTUnwrap((dashboardKept.saved[CapabilitiesStore.KeptRoute.pluginCatalog]?["entries"] as? [[String: Any]])?.first)
        XCTAssertEqual(kept["title"] as? String, "Maps")
        XCTAssertEqual((kept["description"] as? String)?.count, CapabilitiesStore.keptCatalogDescriptionLength)
        XCTAssertNil(kept["screenshots"])
        XCTAssertNil(kept["known_issues"])
        XCTAssertNil(kept["capabilities"])
    }

    func testThePluginCatalogFallsBackToHermesRoute() async {
        let requester = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [[String: Any]]()],
            "/api/dashboard/plugins/catalog": ["entries": [["name": "Maps"]]],
        ])
        requester.failures[CapabilitiesStore.KeptRoute.keptPluginCatalog] = DashboardTicketBridgeError.http(status: 501, detail: "another way")
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        await store.loadPlugins()
        XCTAssertEqual(store.pluginCatalog.map(\.name), ["Maps"])
        XCTAssertFalse(store.pluginCatalogFailed)
    }

    /// Turning a plugin on or off while the catalog is read changes only the
    /// installed list: the catalog read still lands.
    func testSwitchingAPluginKeepsTheCatalogReadOnItsWay() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [["name": "Weather", "source": "git", "runtime_status": "disabled"]]],
            "/api/dashboard/plugins/catalog": ["entries": [["name": "Maps"]]],
            "plugins.manage toggle": ["ok": true],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default", plugins: requester.manage)
        var held: CheckedContinuation<Void, Never>?
        requester.beforeAnswering = { path in
            guard path == "/api/dashboard/plugins/catalog", held == nil else { return }
            await withCheckedContinuation { held = $0 }
        }
        let load = Task { await store.loadPlugins() }
        let deadline = Date().addingTimeInterval(5)
        while held == nil || store.plugins.isEmpty {
            guard Date() < deadline else {
                held?.resume()
                load.cancel()
                return XCTFail("the catalog read never started")
            }
            await Task.yield()
        }
        try await store.setPluginEnabled(store.plugins[0], enabled: true)
        held?.resume()
        await load.value
        XCTAssertEqual(store.pluginCatalog.map(\.name), ["Maps"])
        XCTAssertFalse(store.pluginCatalogFailed)
    }

    func testAnOlderCapabilityLoadNeverOverwritesANewerOne() async {
        let requester = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [["name": "Weather", "source": "git", "runtime_status": "disabled"]]],
            "/api/dashboard/plugins/catalog": ["entries": [[String: Any]]()],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        var held: CheckedContinuation<Void, Never>?
        requester.beforeAnswering = { path in
            guard path == "/api/dashboard/plugins/hub", held == nil else { return }
            await withCheckedContinuation { held = $0 }
        }

        // A refresh leaves, then a newer one reads the list after a change.
        let older = Task { await store.loadPlugins() }
        while held == nil { await Task.yield() }
        XCTAssertTrue(store.pluginCatalogLoading, "the tab says the catalog is loading while it's read")
        requester.responses["/api/dashboard/plugins/hub"] = ["plugins": [
            ["name": "Weather", "source": "git", "runtime_status": "enabled"],
            ["name": "Maps", "source": "git", "runtime_status": "enabled"],
        ]]
        await store.loadPlugins()
        held?.resume()
        await older.value

        XCTAssertEqual(Set(store.plugins.map(\.name)), ["Weather", "Maps"], "the older answer arrived last but is older")
        XCTAssertEqual(store.plugins.first { $0.name == "Weather" }?.isEnabled, true)
        XCTAssertFalse(store.pluginCatalogLoading, "the newest read cleared it, and the older one's end doesn't set it again")

        // The official skills say so the same way.
        var heldSkills: CheckedContinuation<Void, Never>?
        requester.responses["/api/skills/hub/official"] = ["skills": [[String: Any]]()]
        requester.beforeAnswering = { path in
            guard path.hasPrefix("/api/skills/hub/official"), heldSkills == nil else { return }
            await withCheckedContinuation { heldSkills = $0 }
        }
        let skills = Task { await store.loadOfficialSkills() }
        while heldSkills == nil { await Task.yield() }
        XCTAssertTrue(store.officialSkillsLoading)
        heldSkills?.resume()
        await skills.value
        XCTAssertFalse(store.officialSkillsLoading)

        // A read that fails says so, a retry that lands clears it, and a
        // read cut off by leaving the tab says nothing either way.
        requester.beforeAnswering = nil
        requester.failures["/api/skills/hub/official"] = URLError(.timedOut)
        requester.failures["/api/dashboard/plugins/catalog"] = URLError(.timedOut)
        await store.loadOfficialSkills()
        await store.loadPlugins()
        XCTAssertTrue(store.officialSkillsFailed, "the tab says the catalog couldn't be read")
        XCTAssertTrue(store.pluginCatalogFailed)
        requester.failures = [:]
        await store.loadOfficialSkills()
        await store.loadPlugins()
        XCTAssertFalse(store.officialSkillsFailed, "Try Again that lands clears it")
        XCTAssertFalse(store.pluginCatalogFailed)
        var heldCut: CheckedContinuation<Void, Never>?
        requester.beforeAnswering = { path in
            guard path.hasPrefix("/api/skills/hub/official"), heldCut == nil else { return }
            await withCheckedContinuation { heldCut = $0 }
        }
        let cut = Task { await store.loadOfficialSkills() }
        while heldCut == nil { await Task.yield() }
        cut.cancel()
        heldCut?.resume()
        await cut.value
        XCTAssertFalse(store.officialSkillsFailed, "a read cut off isn't the catalog failing")
    }

    /// A catalog connector's keys go to the profile's .env, only the
    /// variables its entry declares, never its config.
    func testAConnectorKeyIsSetInTheProfileEnvOnly() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/mcp/servers": ["servers": [["name": "linear", "transport": "http", "url": "https://l", "enabled": true]]],
            "/api/mcp/catalog": ["entries": [
                ["name": "linear", "description": "Issues", "auth_type": "api_key", "installed": true,
                 "required_env": [["name": "LINEAR_API_KEY", "prompt": "Linear API key", "required": true]]],
                ["name": "notion", "description": "Pages", "auth_type": "oauth"],
            ]],
            "/api/env": ["ok": true],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        await store.loadConnectors()
        let linear = try XCTUnwrap(store.connectorCatalog.first { $0.name == "linear" })
        let notion = try XCTUnwrap(store.connectorCatalog.first { $0.name == "notion" })
        let fields = try XCTUnwrap(ConnectorKeysSection.fields(linear))
        XCTAssertEqual(fields.map(\.name), ["LINEAR_API_KEY"])
        XCTAssertNil(ConnectorKeysSection.fields(notion), "an OAuth connector signs in instead")
        XCTAssertEqual(ConnectorKeysSection.values(["LINEAR_API_KEY": "  lin-key  ", "OTHER": "x"], fields: fields),
                       ["LINEAR_API_KEY": "lin-key"])
        XCTAssertTrue(ConnectorKeysSection.values(["LINEAR_API_KEY": "   "], fields: fields).isEmpty)

        requester.calls.removeAll()
        try await store.setConnectorKeys("linear", ["LINEAR_API_KEY": "lin-key", "PATH": "/tmp"])
        let writes = requester.calls.filter { $0.method != "GET" }
        XCTAssertEqual(writes.count, 1, "an undeclared variable isn't written")
        XCTAssertEqual(writes.first?.method, "PUT")
        XCTAssertEqual(writes.first?.path.hasPrefix("/api/env"), true)
        XCTAssertEqual(writes.first?.body?["key"] as? String, "LINEAR_API_KEY")
        XCTAssertEqual(writes.first?.body?["value"] as? String, "lin-key")
        XCTAssertEqual(writes.first?.body?["profile"] as? String, "work")
    }

    /// After a key save the list is read again from the host, and the server
    /// is tested only if that read says it's on: a switch turned on another
    /// device meanwhile counts, and a read that fails tests nothing.
    func testAKeySaveTestsTheServerOnlyIfTheHostSaysItsOn() async throws {
        let on: [String: Any] = ["servers": [["name": "linear", "transport": "http", "url": "https://l", "enabled": true]]]
        let off: [String: Any] = ["servers": [["name": "linear", "transport": "http", "url": "https://l", "enabled": false]]]
        let requester = CapabilityMockRequester(responses: [
            "/api/mcp/servers": on,
            "/api/mcp/catalog": ["entries": []],
            "/api/mcp/servers/linear/test": ["ok": true],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        await store.loadConnectors()
        func tests() -> Int { requester.calls.filter { $0.path.hasPrefix("/api/mcp/servers/linear/test") }.count }

        requester.calls.removeAll()
        await store.testAfterKeySave("linear")
        XCTAssertEqual(tests(), 1, "on as the save ends")

        requester.calls.removeAll()
        await store.testAfterKeySave("linear", savedAny: false)
        XCTAssertTrue(requester.calls.isEmpty, "a save that took no key reads and tests nothing")

        // Turned off elsewhere: the phone's list still says on.
        requester.responses["/api/mcp/servers"] = off
        requester.calls.removeAll()
        await store.testAfterKeySave("linear")
        XCTAssertEqual(tests(), 0, "turned off on another device meanwhile")
        XCTAssertEqual(store.servers.first?.enabled, false)

        // A read that fails tests nothing, even where the list showed it on.
        requester.responses["/api/mcp/servers"] = on
        await store.loadConnectors()
        await store.probe("linear")
        XCTAssertNotNil(store.probes["linear"])
        requester.failures["/api/mcp/servers"] = URLError(.timedOut)
        requester.calls.removeAll()
        await store.testAfterKeySave("linear")
        XCTAssertEqual(tests(), 0, "no test on a list that couldn't be read again")
        XCTAssertNil(store.probes["linear"], "the old key's result isn't kept")
    }

    /// A test already running when a key is saved read the old key: it runs
    /// again once it's done, on the saved key.
    func testAConnectorTestRunningWhenAKeyIsSavedRunsAgain() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/mcp/servers": ["servers": [["name": "linear", "transport": "http", "url": "https://l", "enabled": true]]],
            "/api/mcp/catalog": ["entries": [
                ["name": "linear", "description": "Issues", "auth_type": "api_key", "installed": true,
                 "required_env": [["name": "LINEAR_API_KEY", "prompt": "Linear API key", "required": true]]],
            ]],
            "/api/env": ["ok": true],
            "/api/mcp/servers/linear/test": ["ok": true],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        await store.loadConnectors()
        requester.calls.removeAll()
        var held: CheckedContinuation<Void, Never>?
        requester.beforeAnswering = { path in
            guard path == "/api/mcp/servers/linear/test", held == nil else { return }
            await withCheckedContinuation { held = $0 }
        }
        let test = Task { await store.probe("linear") }
        while held == nil { await Task.yield() }
        try await store.setConnectorKeys("linear", ["LINEAR_API_KEY": "new-key"])
        held?.resume()
        await test.value
        let tests = requester.calls.filter { $0.path.hasPrefix("/api/mcp/servers/linear/test") }
        XCTAssertEqual(tests.count, 2, "tested again after the key was saved")
        XCTAssertEqual(store.probes["linear"]?.ok, true)
    }

    /// A save that fails after its first key still reruns a test running on
    /// the old key: the key Hermes took is the one the server now reads.
    func testAConnectorKeySaveThatFailsPartWayRunsARunningTestAgain() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/mcp/servers": ["servers": [["name": "jira", "transport": "http", "url": "https://j", "enabled": true]]],
            "/api/mcp/catalog": ["entries": [
                ["name": "jira", "description": "Issues", "auth_type": "api_key", "installed": true,
                 "required_env": [["name": "JIRA_EMAIL", "prompt": "Email", "required": true],
                                  ["name": "JIRA_TOKEN", "prompt": "Token", "required": true]]],
            ]],
            "/api/env": ["ok": true],
            "/api/mcp/servers/jira/test": ["ok": true],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        await store.loadConnectors()
        requester.calls.removeAll()
        var held: CheckedContinuation<Void, Never>?
        var writes = 0
        requester.beforeAnswering = { path in
            if path == "/api/env" {
                writes += 1
                if writes == 2 { requester.failures["PUT /api/env"] = URLError(.timedOut) }
                return
            }
            guard path == "/api/mcp/servers/jira/test", held == nil else { return }
            await withCheckedContinuation { held = $0 }
        }
        let test = Task { await store.probe("jira") }
        while held == nil { await Task.yield() }
        var saved: [String] = []
        do {
            try await store.setConnectorKeys("jira", ["JIRA_EMAIL": "me@example.com", "JIRA_TOKEN": "token"]) { saved.append($0) }
            XCTFail("the second key's write fails")
        } catch {}
        XCTAssertEqual(saved, ["JIRA_EMAIL"], "only the key Hermes took is saved")
        held?.resume()
        await test.value
        let tests = requester.calls.filter { $0.path.hasPrefix("/api/mcp/servers/jira/test") }
        XCTAssertEqual(tests.count, 2, "tested again on the key that was saved")
    }

    /// A switch to another profile between two keys stops the save: the
    /// key left isn't written to the profile switched to.
    func testAConnectorKeySaveStopsWhenTheProfileChanges() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/mcp/servers": ["servers": [["name": "jira", "transport": "http", "url": "https://j", "enabled": true]]],
            "/api/mcp/catalog": ["entries": [
                ["name": "jira", "description": "Issues", "auth_type": "api_key", "installed": true,
                 "required_env": [["name": "JIRA_EMAIL", "prompt": "Email", "required": true],
                                  ["name": "JIRA_TOKEN", "prompt": "Token", "required": true]]],
            ]],
            "/api/env": ["ok": true],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        await store.loadConnectors()
        requester.calls.removeAll()
        requester.beforeAnswering = { path in
            if path == "/api/env" { store.configure(requester: requester, profile: "home") }
        }
        var saved: [String] = []
        do {
            try await store.setConnectorKeys("jira", ["JIRA_EMAIL": "me@example.com", "JIRA_TOKEN": "tok"]) { saved.append($0) }
            XCTFail("the save stops at the switch")
        } catch {
            XCTAssertEqual(error as? CapabilitiesStoreError, .profileChanged)
        }
        let writes = requester.calls.filter { $0.method == "PUT" }
        XCTAssertEqual(writes.map { $0.body?["key"] as? String }, ["JIRA_EMAIL"])
        XCTAssertEqual(saved, ["JIRA_EMAIL"], "the page hears which key Hermes took")
        XCTAssertFalse(writes.contains { $0.body?["profile"] as? String == "home" })
    }

    // MARK: Plugin settings

    /// A plugin settings save writes its keys to the profile's `.env` first,
    /// one by one, then hands the values and the profile to the settings call.
    func testAPluginSettingsSaveWritesKeysThenTheValues() async throws {
        let requester = CapabilityMockRequester(responses: ["/api/env": ["ok": true]])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        var order: [String] = []
        requester.beforeAnswering = { path in order.append(path) }
        var sent: ([String: Any], String)?
        let save = PluginSettings.Save(values: ["days": 7], secrets: ["B_KEY": "b", "A_KEY": "a"])
        _ = try await store.savePluginSettings(save: save) { values, profile in
            order.append("settings")
            sent = (values, profile)
            return nil
        }
        XCTAssertEqual(order, ["/api/env", "/api/env", "settings"])
        let writes = requester.calls.filter { $0.method == "PUT" }
        XCTAssertEqual(writes.map { $0.body?["key"] as? String }, ["A_KEY", "B_KEY"])
        XCTAssertEqual(writes.map { $0.body?["profile"] as? String }, [nil, nil], "the default profile is the dashboard's own")
        XCTAssertEqual(sent?.0["days"] as? Int, 7)
        XCTAssertEqual(sent?.1, "default")
    }

    /// Each bot keeps its own plugin settings: another profile's save
    /// writes its keys to that profile's `.env` and its values for it.
    func testAPluginSettingsSaveOnAnotherProfileWritesItsOwn() async throws {
        let requester = CapabilityMockRequester(responses: ["/api/env": ["ok": true]])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        var sentProfile: String?
        _ = try await store.savePluginSettings(save: PluginSettings.Save(values: ["days": 7], secrets: ["A_KEY": "a"])) { _, profile in
            sentProfile = profile
            return nil
        }
        XCTAssertEqual(sentProfile, "work")
        let writes = requester.calls.filter { $0.method == "PUT" }
        XCTAssertEqual(writes.map(\.path), ["/api/env?profile=work"])
        XCTAssertEqual(writes.first?.body?["profile"] as? String, "work")
    }

    /// A switch after the first key stops the rest, and the error says some
    /// keys were saved rather than that nothing was.
    func testAPluginSettingsSaveStopsAtASwitchAndSaysWhatLanded() async throws {
        let requester = CapabilityMockRequester(responses: ["/api/env": ["ok": true]])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        requester.beforeAnswering = { path in
            if path == "/api/env" { store.configure(requester: requester, profile: "home") }
        }
        var called = false
        do {
            _ = try await store.savePluginSettings(save: PluginSettings.Save(values: ["days": 7], secrets: ["A_KEY": "a", "B_KEY": "b"])) { _, _ in
                called = true
                return nil
            }
            XCTFail("the save stops at the switch")
        } catch {
            let partial = try XCTUnwrap(error as? PluginSettings.PartialSave, "a partial save says so")
            XCTAssertEqual(partial.saved, ["A_KEY"])
            XCTAssertTrue(partial.switched)
        }
        XCTAssertFalse(called)
        let writes = requester.calls.filter { $0.method == "PUT" }
        XCTAssertEqual(writes.map { $0.body?["key"] as? String }, ["A_KEY"])
        XCTAssertFalse(writes.contains { $0.body?["profile"] as? String == "home" })
    }

    /// A plugin settings save pressed before a dashboard switch writes
    /// nothing through the store pointed at the new one.
    func testAPluginSettingsSavePressedBeforeASwitchWritesNothing() async throws {
        let requester = CapabilityMockRequester(responses: ["/api/env": ["ok": true]])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        let pressed = store.generation
        store.configure(requester: requester, profile: "default")
        var called = false
        do {
            _ = try await store.savePluginSettings(save: PluginSettings.Save(values: ["days": 7], secrets: ["A_KEY": "a"]), generation: pressed) { _, _ in
                called = true
                return nil
            }
            XCTFail("a save from before the switch is turned down")
        } catch {
            XCTAssertEqual(error as? CapabilitiesStoreError, .profileChanged)
        }
        XCTAssertFalse(called)
        XCTAssertTrue(requester.calls.isEmpty)
    }

    /// A save pressed before a switch writes nothing on the profile switched to.
    func testAConnectorKeySavePressedBeforeASwitchWritesNothing() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/mcp/servers": ["servers": [["name": "linear", "transport": "http", "url": "https://l", "enabled": true]]],
            "/api/mcp/catalog": ["entries": [
                ["name": "linear", "description": "Issues", "auth_type": "api_key", "installed": true,
                 "required_env": [["name": "LINEAR_API_KEY", "prompt": "Linear API key", "required": true]]],
            ]],
            "/api/env": ["ok": true],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        let pressed = store.generation
        store.configure(requester: requester, profile: "home")
        await store.loadConnectors()
        requester.calls.removeAll()
        do {
            try await store.setConnectorKeys("linear", ["LINEAR_API_KEY": "lin-key"], generation: pressed)
            XCTFail("a save from before the switch is turned down")
        } catch {
            XCTAssertEqual(error as? CapabilitiesStoreError, .profileChanged)
        }
        XCTAssertTrue(requester.calls.filter { $0.method == "PUT" }.isEmpty)
    }

    /// Opening a server from the Connectors list cancels the list's tests;
    /// a test already sent still lands, and isn't shown as interrupted (#1570).
    func testAConnectorTestFinishesWhenTheListThatStartedItGoesAway() async {
        let requester = CapabilityMockRequester(responses: [
            "/api/mcp/servers": ["servers": [
                ["name": "griply", "transport": "http", "url": "https://g", "enabled": true],
                ["name": "linear", "transport": "http", "url": "https://l", "enabled": true],
            ]],
            "/api/mcp/catalog": ["entries": [[String: Any]]()],
            "/api/mcp/servers/griply/test": ["ok": true, "tools": [["name": "list_goals"]]],
            "/api/mcp/servers/linear/test": ["ok": true],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        await store.loadConnectors()
        var held: CheckedContinuation<Void, Never>?
        requester.beforeAnswering = { path in
            guard path == "/api/mcp/servers/griply/test", held == nil else { return }
            await withCheckedContinuation { held = $0 }
        }

        let list = Task { await store.probeServers() }
        while held == nil { await Task.yield() }
        list.cancel()
        held?.resume()
        await list.value
        while store.probing.contains("griply") { await Task.yield() }

        XCTAssertEqual(store.probes["griply"]?.ok, true)
        XCTAssertEqual(store.probes["griply"]?.tools.map(\.name), ["list_goals"])
    }

    /// Leaving the list while its first tests run starts no more of them.
    func testLeavingTheConnectorsListStartsNoMoreTests() async {
        let names = ["a", "b", "c", "d", "e"]
        var responses: [String: [String: Any]] = [
            "/api/mcp/servers": ["servers": names.map { ["name": $0, "transport": "http", "url": "https://\($0)", "enabled": true] }],
            "/api/mcp/catalog": ["entries": [[String: Any]]()],
        ]
        for name in names { responses["/api/mcp/servers/\(name)/test"] = ["ok": true] }
        let requester = CapabilityMockRequester(responses: responses)
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        await store.loadConnectors()
        var held: [CheckedContinuation<Void, Never>] = []
        requester.beforeAnswering = { path in
            guard path.hasSuffix("/test") else { return }
            await withCheckedContinuation { held.append($0) }
        }

        let list = Task { await store.probeServers() }
        while held.count < 3 { await Task.yield() }
        list.cancel()
        held.forEach { $0.resume() }
        await list.value

        XCTAssertEqual(requester.calls.filter { $0.path.hasSuffix("/test") }.count, 3)
        XCTAssertEqual(store.probes.count, 3)
        XCTAssertTrue(store.probing.isEmpty)
    }

    /// A profile switch while the first tests run starts none of the rest,
    /// and a test picked before it sends nothing: the names were the old
    /// profile's (#2387).
    func testAProfileSwitchStartsNoMoreOfTheOldProfilesTests() async {
        let names = ["a", "b", "c", "d", "e"]
        var responses: [String: [String: Any]] = [
            "/api/mcp/servers": ["servers": names.map { ["name": $0, "transport": "http", "url": "https://\($0)", "enabled": true] }],
            "/api/mcp/catalog": ["entries": [[String: Any]]()],
        ]
        for name in names { responses["/api/mcp/servers/\(name)/test"] = ["ok": true] }
        let requester = CapabilityMockRequester(responses: responses)
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        await store.loadConnectors()
        let picked = store.generation
        var held: [CheckedContinuation<Void, Never>] = []
        requester.beforeAnswering = { path in
            guard path.hasSuffix("/test") else { return }
            await withCheckedContinuation { held.append($0) }
        }

        let list = Task { await store.probeServers() }
        while held.count < 3 { await Task.yield() }
        store.configure(requester: requester, profile: "work")
        held.forEach { $0.resume() }
        await list.value
        XCTAssertEqual(requester.calls.filter { $0.path.hasSuffix("/test") }.count, 3)

        requester.beforeAnswering = nil
        await store.probe("d", generation: picked)
        XCTAssertEqual(requester.calls.filter { $0.path.hasSuffix("/test") }.count, 3, "a stale test is never sent")
        XCTAssertFalse(requester.calls.contains { $0.path.contains("profile=work") && $0.path.hasSuffix("/test") })
    }

    /// A test cancelled under it (the dashboard gone) isn't a failed test:
    /// nothing is recorded, so it's tested again.
    func testACancelledConnectorTestRecordsNothing() async {
        let requester = CapabilityMockRequester(responses: [
            "/api/mcp/servers": ["servers": [["name": "griply", "transport": "http", "url": "https://g", "enabled": true]]],
            "/api/mcp/catalog": ["entries": [[String: Any]]()],
        ])
        requester.failures["/api/mcp/servers/griply/test"] = CancellationError()
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        await store.loadConnectors()

        await store.probe("griply")
        XCTAssertNil(store.probes["griply"])
        XCTAssertTrue(store.probing.isEmpty)
    }

    // MARK: Editing a server (#1570)

    func testTheServerFormChangesOnlyItsFieldsAndKeepsTheRest() throws {
        var edit = ConnectorServerEdit(name: "griply", entry: [
            "url": "https://mcp.griply.app/mcp",
            "headers": ["Authorization": "Bearer ${MCP_GRIPLY_API_KEY}"],
            "timeout": 30,
        ])
        XCTAssertTrue(edit.isRemote)
        XCTAssertTrue(edit.json.contains("${MCP_GRIPLY_API_KEY}"), "a key shows as its reference")
        edit.url = "  https://mcp.griply.app/v2  "
        edit.name = "Griply"
        let saved = try edit.saved(fromJSON: false)
        XCTAssertEqual(saved.name, "Griply")
        XCTAssertEqual(saved.entry["url"] as? String, "https://mcp.griply.app/v2")
        XCTAssertEqual((saved.entry["headers"] as? [String: String])?["Authorization"], "Bearer ${MCP_GRIPLY_API_KEY}")
        XCTAssertEqual(saved.entry["timeout"] as? Int, 30)
        XCTAssertTrue(edit.renameSignsOut(auth: "oauth"))
        XCTAssertFalse(edit.renameSignsOut(auth: "header"))

        // The JSON shows the form's change, and the form what the JSON says.
        try edit.showJSON()
        XCTAssertTrue(edit.json.contains("https://mcp.griply.app/v2"))
        edit.json = #"{"url": "https://other.example/mcp", "enabled": false}"#
        try edit.showForm()
        XCTAssertEqual(edit.url, "https://other.example/mcp")
        XCTAssertEqual(try edit.saved(fromJSON: true).entry["enabled"] as? Bool, false)

        edit.url = ""
        XCTAssertThrowsError(try edit.saved(fromJSON: false)) { XCTAssertEqual($0 as? ConnectorServerEdit.Problem, .noTarget) }
        edit.name = " "
        XCTAssertThrowsError(try edit.saved(fromJSON: false)) { XCTAssertEqual($0 as? ConnectorServerEdit.Problem, .noName) }
    }

    // MARK: Adding a server (#1570)

    func testANewServerChoosesHowItIsReachedAndHowItSignsIn() throws {
        var edit = ConnectorServerEdit.newServer()
        XCTAssertTrue(edit.isNew)
        XCTAssertTrue(edit.isRemote, "a new server starts on an address")
        edit.name = " griply "
        edit.url = "https://mcp.griply.app/mcp"

        edit.signIn = .token
        XCTAssertThrowsError(try edit.added(fromJSON: false)) { XCTAssertEqual($0 as? ConnectorServerEdit.Problem, .noToken) }
        edit.token = "  abc123 "
        var added = try edit.added(fromJSON: false)
        XCTAssertEqual(added.name, "griply")
        XCTAssertEqual(added.bearerToken, "abc123", "Hermes keeps the token in .env")
        XCTAssertEqual(added.entry as NSDictionary, ["url": "https://mcp.griply.app/mcp"] as NSDictionary, "the entry never holds it")

        edit.signIn = .oauth
        added = try edit.added(fromJSON: false)
        XCTAssertNil(added.bearerToken)
        XCTAssertEqual(added.entry["auth"] as? String, "oauth")

        // The JSON carries the form's choice, and a JSON token never goes.
        try edit.showJSON()
        XCTAssertTrue(edit.json.contains(#""auth" : "oauth""#))
        edit.json = #"{"url": "https://mcp.griply.app/mcp", "headers": {"X-Team": "core"}}"#
        try edit.showForm()
        XCTAssertEqual(edit.signIn, ConnectorServerEdit.SignIn.none, "the JSON dropped OAuth")
        edit.signIn = .token
        XCTAssertNil(try edit.added(fromJSON: true).bearerToken)
        XCTAssertEqual((try edit.added(fromJSON: false).entry["headers"] as? [String: String])?["X-Team"], "core", "the JSON's other keys stay")

        // A command drops the address and its sign-in.
        edit.signIn = .oauth
        edit.setReachedByAddress(false)
        edit.command = "npx"
        edit.arguments = "-y\n@griply/mcp"
        added = try edit.added(fromJSON: false)
        XCTAssertNil(added.bearerToken)
        XCTAssertNil(added.entry["url"])
        XCTAssertNil(added.entry["auth"])
        XCTAssertEqual(added.entry["command"] as? String, "npx")
        XCTAssertEqual(added.entry["args"] as? [String], ["-y", "@griply/mcp"])
    }

    func testANewServerMovesBetweenTheFormAndJSONHalfFilled() throws {
        var edit = ConnectorServerEdit.newServer()
        try edit.showJSON()
        XCTAssertTrue(edit.json.contains(#""url""#), "the JSON shows where the address goes")
        edit.json = "{}"
        try edit.showForm()
        try edit.formatJSON()
        XCTAssertThrowsError(try edit.added(fromJSON: true)) { XCTAssertEqual($0 as? ConnectorServerEdit.Problem, .noName) }
        edit.name = "files"
        XCTAssertThrowsError(try edit.added(fromJSON: true)) { XCTAssertEqual($0 as? ConnectorServerEdit.Problem, .noTarget) }
        XCTAssertThrowsError(try edit.added(fromJSON: false)) { XCTAssertEqual($0 as? ConnectorServerEdit.Problem, .noTarget) }

        // An existing server's form can't switch how it's reached.
        var existing = ConnectorServerEdit(name: "griply", entry: ["url": "https://mcp.griply.app/mcp"])
        existing.setReachedByAddress(false)
        XCTAssertTrue(existing.isRemote)
        XCTAssertFalse(existing.isNew)
    }

    func testAnAddedServersNumbersReachHermesAsNumbers() throws {
        // The JSON typed in Add MCP Server goes out through AnyCodable.from.
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(#"{"timeout": 1, "enabled": true, "args": [0, "x"]}"#.utf8)
        ) as? [String: Any])
        XCTAssertEqual(AnyCodable.from(parsed), .object([
            "timeout": .number(1),
            "enabled": .bool(true),
            "args": .array([.number(0), .string("x")]),
        ]))
        XCTAssertEqual(AnyCodable.from(["on": false, "port": 0] as [String: Any]), .object(["on": .bool(false), "port": .number(0)]))
    }

    func testAnAddedServerShowsFromHermesListOnlyOnTheProfileItWasAddedTo() async {
        let requester = CapabilityMockRequester(responses: [
            "/api/mcp/servers": ["servers": [["name": "griply", "transport": "http", "url": "https://mcp.griply.app/mcp", "enabled": false]]],
            "/api/mcp/catalog": ["entries": [[String: Any]]()],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        let callsBefore = requester.calls.count

        await store.serverAdded("griply", entry: ["url": "https://mcp.griply.app/mcp"], generation: store.generation &+ 1)
        XCTAssertTrue(store.servers.isEmpty, "after a switch nothing changes")
        XCTAssertEqual(requester.calls.count, callsBefore)

        await store.serverAdded("griply", entry: ["url": "https://mcp.griply.app/mcp"], generation: store.generation)
        XCTAssertEqual(store.servers.map(\.name), ["griply"])
        XCTAssertTrue(requester.calls.contains { $0.path == "/api/mcp/servers?profile=work" && $0.method == "GET" })
        XCTAssertFalse(requester.calls.contains { $0.path.hasSuffix("/test") }, "a server that's off isn't tested")
    }

    func testServerJSONMustBeOneObjectWithAnAddressOrCommand() {
        var edit = ConnectorServerEdit(name: "files", entry: ["command": "npx", "args": ["-y", "server-filesystem"]])
        XCTAssertFalse(edit.isRemote)
        XCTAssertEqual(edit.arguments, "-y\nserver-filesystem")
        edit.arguments = "-y\n\n  server-filesystem\n/tmp  "
        XCTAssertEqual(try edit.formEntry()["args"] as? [String], ["-y", "server-filesystem", "/tmp"])

        edit.json = "{ not json"
        XCTAssertThrowsError(try edit.showForm()) { XCTAssertEqual($0 as? ConnectorServerEdit.Problem, .invalidJSON) }
        edit.json = #"["npx"]"#
        XCTAssertThrowsError(try edit.jsonEntry()) { XCTAssertEqual($0 as? ConnectorServerEdit.Problem, .notAnObject) }
        edit.json = #"{"timeout": 5}"#
        XCTAssertThrowsError(try edit.jsonEntry()) { XCTAssertEqual($0 as? ConnectorServerEdit.Problem, .noTarget) }
    }

    func testSavingAServerReplacesOnlyItInTheProfilesMap() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/config": ["mcp_servers": [
                "griply": ["url": "https://old", "headers": ["Authorization": "Bearer ${MCP_GRIPLY_API_KEY}"]],
                "linear": ["url": "https://l", "enabled": false],
            ]],
            "/api/mcp/servers": ["ok": true, "servers": [["name": "Griply", "transport": "http", "url": "https://new", "enabled": false]]],
            "/api/mcp/catalog": ["entries": [[String: Any]]()],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")

        let entry = try await store.serverConfig("griply")
        XCTAssertEqual(entry["url"] as? String, "https://old")
        XCTAssertEqual(requester.calls.last?.path, "/api/config?include_defaults=false&profile=work")

        try await store.saveServer(original: "griply", loaded: entry, name: "Griply", entry: ["url": "https://new"], openedOn: store.generation)
        let put = try XCTUnwrap(requester.calls.first { $0.method == "PUT" })
        XCTAssertEqual(put.path, "/api/mcp/servers?profile=work")
        XCTAssertEqual(put.body?["profile"] as? String, "work")
        let servers = try XCTUnwrap(put.body?["servers"] as? [String: Any])
        XCTAssertEqual(Set(servers.keys), ["Griply", "linear"], "a rename drops the old name")
        XCTAssertEqual((servers["linear"] as? [String: Any])?["enabled"] as? Bool, false, "other servers go back as they were")
        XCTAssertEqual(store.servers.map(\.name), ["Griply"])

        do {
            try await store.saveServer(original: "Griply", loaded: entry, name: "linear", entry: ["url": "https://x"], openedOn: store.generation)
            XCTFail("a taken name is refused")
        } catch {
            XCTAssertEqual(error as? ConnectorServerEdit.Problem, .gone("Griply"), "the host's map still says griply")
        }
        do {
            try await store.saveServer(original: "griply", loaded: entry, name: "linear", entry: ["url": "https://x"], openedOn: store.generation)
            XCTFail("a taken name is refused")
        } catch {
            XCTAssertEqual(error as? ConnectorServerEdit.Problem, .nameTaken("linear"))
        }
    }

    func testTheFormFollowsAServerMovedBetweenAddressAndCommandInJSON() throws {
        var edit = ConnectorServerEdit(name: "files", entry: ["command": "npx", "args": ["-y", 3]])
        // Untouched arguments go back as they were, numbers included, and
        // an edit elsewhere keeps the number.
        XCTAssertEqual((try edit.formEntry()["args"] as? [Any])?.last as? Int, 3)
        edit.arguments = "-y\n--port\n3"
        let edited = try XCTUnwrap(try edit.formEntry()["args"] as? [Any])
        XCTAssertEqual(edited.count, 3)
        XCTAssertEqual(edited[1] as? String, "--port")
        XCTAssertEqual(edited[2] as? Int, 3)
        // An original is reused once: a second "3" is the text typed.
        edit.arguments = "-y\n3\n3"
        let twice = try XCTUnwrap(try edit.formEntry()["args"] as? [Any])
        XCTAssertEqual(twice[1] as? Int, 3)
        XCTAssertEqual(twice[2] as? String, "3")
        edit.arguments = "-y\n3"
        try edit.showJSON()
        edit.json = #"{"url": "https://files.example/mcp"}"#
        try edit.showForm()
        XCTAssertTrue(edit.isRemote)
        XCTAssertEqual(try edit.saved(fromJSON: false).entry["url"] as? String, "https://files.example/mcp")
    }

    func testEditingOneArgumentKeepsEmptyAndSpacedOnes() throws {
        var edit = ConnectorServerEdit(name: "files", entry: ["command": "npx", "args": ["--name", "", " x", "old"]])
        edit.arguments = "--name\n\n x\nnew"
        XCTAssertEqual(try edit.formEntry()["args"] as? [String], ["--name", "", " x", "new"])
    }

    func testAChangedNumberArgumentStaysANumber() throws {
        var edit = ConnectorServerEdit(name: "files", entry: ["command": "npx", "args": ["--port", 8080, true]])
        edit.arguments = "--port\n9090\nfalse"
        let args = try XCTUnwrap(try edit.formEntry()["args"] as? [Any])
        XCTAssertEqual(args[1] as? Int, 9090, "a number changed into a number stays one")
        XCTAssertEqual(args[2] as? String, "false", "a flag isn't a number: the text typed")
        edit.arguments = "--port\nauto\ntrue"
        XCTAssertEqual((try edit.formEntry()["args"] as? [Any])?[1] as? String, "auto", "a number changed into words is the words")
        // Lines moved: --verbose deleted above the port.
        edit = ConnectorServerEdit(name: "files", entry: ["command": "npx", "args": ["--verbose", "--port", 8080]])
        edit.arguments = "--port\n9090"
        let shifted = try XCTUnwrap(try edit.formEntry()["args"] as? [Any])
        XCTAssertEqual(shifted.count, 2)
        XCTAssertEqual(shifted[1] as? Int, 9090, "the number is found however the lines moved")
        // A number typed on a new line, after the number was changed into
        // words, is text: it replaced nothing.
        edit = ConnectorServerEdit(name: "files", entry: ["command": "npx", "args": ["--port", 8080]])
        edit.arguments = "--port\n--debug\n3000"
        let added = try XCTUnwrap(try edit.formEntry()["args"] as? [Any])
        XCTAssertEqual(added[1] as? String, "--debug")
        XCTAssertEqual(added[2] as? String, "3000")
        edit = ConnectorServerEdit(name: "files", entry: ["command": "npx", "args": ["--verbose", "--port", 8080]])
        // Only text that reads back as typed becomes a number.
        for typed in ["007", "1.10", "1e3", "9090.0"] {
            edit.arguments = "--port\n\(typed)"
            XCTAssertEqual((try edit.formEntry()["args"] as? [Any])?[1] as? String, typed, "\(typed) stays as typed")
        }
    }

    func testAnEditedServerShowsItsSavedEntryWhenTheListCantBeRead() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/config": ["mcp_servers": ["griply": ["url": "https://old"]]],
            "/api/mcp/servers": ["ok": true, "servers": [["name": "griply", "transport": "http", "url": "https://old", "enabled": true]]],
            "/api/mcp/catalog": ["entries": [[String: Any]]()],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        await store.loadConnectors()
        let entry = try await store.serverConfig("griply")
        requester.failures["GET /api/mcp/servers"] = DashboardTicketBridgeError.http(status: 502, detail: "Bad Gateway")
        try await store.saveServer(original: "griply", loaded: entry, name: "griply", entry: ["url": "https://new", "enabled": false], openedOn: store.generation)
        XCTAssertEqual(store.servers.map(\.name), ["griply"])
        XCTAssertEqual(store.servers.first?.url, "https://new", "not the address from before the save")
        XCTAssertEqual(store.servers.first?.enabled, false, "a server saved off isn't started by a re-test")
        XCTAssertEqual(store.servers.first?.args, [], "a remote entry has no arguments")
        XCTAssertFalse(requester.calls.contains { $0.method == "POST" && $0.path.contains("/test") })
        try await store.saveServer(original: "griply", loaded: try await store.serverConfig("griply"), name: "griply", entry: ["command": "npx", "args": ["--port", 9090]], openedOn: store.generation)
        XCTAssertEqual(store.servers.first?.args, ["--port", "9090"], "the saved row's arguments as written")
    }

    func testARenamedServerShowsWhenTheListCantBeReadAfterTheSave() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/config": ["mcp_servers": ["griply": ["url": "https://old"]]],
            "/api/mcp/servers": ["ok": true, "servers": [["name": "griply", "transport": "http", "url": "https://old", "auth": "oauth", "enabled": true]]],
            "/api/mcp/catalog": ["entries": [[String: Any]]()],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        await store.loadConnectors()
        XCTAssertEqual(store.servers.map(\.name), ["griply"])

        let entry = try await store.serverConfig("griply")
        requester.failures["GET /api/mcp/servers"] = DashboardTicketBridgeError.http(status: 502, detail: "Bad Gateway")
        try await store.saveServer(original: "griply", loaded: entry, name: "Griply", entry: ["url": "https://new"], openedOn: store.generation)
        let row = try XCTUnwrap(store.servers.first)
        XCTAssertEqual(store.servers.map(\.name), ["Griply"], "the page follows the rename instead of saying it's gone")
        XCTAssertFalse(store.connectorsError == nil, "the failed reload still says so")
        XCTAssertEqual(store.servers.filter { $0.name == "Griply" }.count, 1, "one row under the saved name")
        XCTAssertEqual(row.url, "https://new")
        XCTAssertNil(row.auth, "the saved entry has no sign-in, whatever the old row had")
        XCTAssertTrue(row.enabled)
    }

    func testAListRowShowsNumberArguments() {
        let rows = ConnectorServer.list(from: ["servers": [["name": "files", "transport": "stdio", "command": "npx", "args": ["--port", 9090, "-y"]]]])
        XCTAssertEqual(rows.first?.args, ["--port", "9090", "-y"])
        // A JSON boolean reads as a word everywhere, not 1.
        let decoded = try? JSONSerialization.jsonObject(with: Data(#"["--watch", true, 8080]"#.utf8)) as? [Any]
        let entry: [String: Any] = ["command": "npx", "args": decoded ?? []]
        XCTAssertEqual(ConnectorServer.saved(name: "files", entry: entry, replacing: nil).args, ["--watch", "true", "8080"])
        XCTAssertEqual(ConnectorServerEdit(name: "files", entry: entry).arguments, "--watch\ntrue\n8080")
        // The catalog's install sheet shows them the same way.
        let catalog = ConnectorCatalogEntry.list(from: ["entries": [["name": "files", "transport": "stdio", "command": "npx", "args": decoded ?? []]]])
        XCTAssertEqual(catalog.first?.args, ["--watch", "true", "8080"])
    }

    func testAServerSaveSendsNothingAfterAProfileSwitch() async throws {
        let config: [String: [String: Any]] = [
            "/api/config": ["mcp_servers": ["griply": ["url": "https://old"]]],
            "/api/mcp/servers": ["ok": true, "servers": [[String: Any]]()],
        ]
        let requester = CapabilityMockRequester(responses: config)
        let other = CapabilityMockRequester(responses: config)
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        requester.beforeAnswering = { path in
            if path == "/api/config" { store.configure(requester: other, profile: "default") }
        }

        do {
            try await store.saveServer(original: "griply", loaded: ["url": "https://old"], name: "griply", entry: ["url": "https://new"], openedOn: store.generation)
            XCTFail("a save after a switch writes nothing")
        } catch {
            XCTAssertEqual(error as? CapabilitiesStoreError, .profileChanged)
        }
        XCTAssertFalse(requester.calls.contains { $0.method == "PUT" })
        XCTAssertTrue(other.calls.isEmpty)
    }

    func testAServerEditorOpenedBeforeASwitchSavesNothing() async {
        let requester = CapabilityMockRequester(responses: [
            "/api/config": ["mcp_servers": ["griply": ["url": "https://old"]]],
            "/api/mcp/servers": ["ok": true],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        let opened = store.generation
        store.configure(requester: requester, profile: "default")
        do {
            try await store.saveServer(original: "griply", loaded: ["url": "https://old"], name: "griply", entry: ["url": "https://new"], openedOn: opened)
            XCTFail("the entry came from another profile")
        } catch {
            XCTAssertEqual(error as? CapabilitiesStoreError, .profileChanged)
        }
        XCTAssertTrue(requester.calls.isEmpty)
    }

    func testAServerChangedOnTheHostWhileEditingIsntOverwritten() async {
        let requester = CapabilityMockRequester(responses: [
            "/api/config": ["mcp_servers": ["griply": ["url": "https://old", "enabled": false]]],
            "/api/mcp/servers": ["ok": true],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        do {
            try await store.saveServer(
                original: "griply",
                loaded: ["url": "https://old"],
                name: "griply",
                entry: ["url": "https://new"],
                openedOn: store.generation
            )
            XCTFail("the host turned it off since the editor read it")
        } catch {
            XCTAssertEqual(error as? ConnectorServerEdit.Problem, .changedOnHost("griply"))
        }
        XCTAssertFalse(requester.calls.contains { $0.method == "PUT" })
    }

    func testATestRunningWhenTheServerIsSavedIsRunAgainOnTheSavedEntry() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/mcp/servers": ["ok": true, "servers": [["name": "griply", "transport": "http", "url": "https://g", "enabled": true]]],
            "/api/mcp/catalog": ["entries": [[String: Any]]()],
            "/api/config": ["mcp_servers": ["griply": ["url": "https://old"]]],
            "/api/mcp/servers/griply/test": ["ok": false, "error": "old address"],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        await store.loadConnectors()
        var held: CheckedContinuation<Void, Never>?
        requester.beforeAnswering = { path in
            guard path == "/api/mcp/servers/griply/test", held == nil else { return }
            await withCheckedContinuation { held = $0 }
        }
        let first = Task { await store.probe("griply") }
        while held == nil { await Task.yield() }

        try await store.saveServer(
            original: "griply",
            loaded: ["url": "https://old"],
            name: "griply",
            entry: ["url": "https://new"],
            openedOn: store.generation
        )
        requester.responses["/api/mcp/servers/griply/test"] = ["ok": true]
        held?.resume()
        await first.value
        // The save's own background test may still be finishing.
        while store.probing.contains("griply") { await Task.yield() }

        XCTAssertEqual(store.probes["griply"]?.ok, true, "the old entry's answer is dropped and the saved one tested")
        XCTAssertGreaterThanOrEqual(requester.calls.filter { $0.path.hasSuffix("/test") }.count, 2)
    }

    func testAHermesWithoutTheEditRouteSaysToUpdate() async {
        let requester = CapabilityMockRequester(responses: [
            "/api/config": ["mcp_servers": ["griply": ["url": "https://old"]]],
        ])
        requester.failures["PUT /api/mcp/servers"] = DashboardTicketBridgeError.http(status: 405, detail: "Method Not Allowed")
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        do {
            try await store.saveServer(original: "griply", loaded: ["url": "https://old"], name: "griply", entry: ["url": "https://new"], openedOn: store.generation)
            XCTFail("a 405 is a Hermes without the route")
        } catch {
            XCTAssertEqual(error as? CapabilitiesStoreError, .editUnsupported)
        }
    }

    func testARefreshOnItsWayDoesntUndoASwitchFlippedMeanwhile() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [["name": "Weather", "source": "git", "runtime_status": "disabled"]]],
            "/api/dashboard/plugins/catalog": ["entries": [[String: Any]]()],
            "plugins.manage toggle": ["ok": true],
            "/api/mcp/servers": ["servers": [["name": "linear", "transport": "http", "url": "https://l", "enabled": false]]],
            "/api/mcp/catalog": ["entries": [[String: Any]]()],
            "/api/mcp/servers/linear/enabled": ["ok": true],
            "/api/mcp/servers/linear/test": ["ok": true],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default", plugins: requester.manage)
        await store.loadPlugins()
        await store.loadConnectors()
        var held: [CheckedContinuation<Void, Never>] = []
        var holding: Set<String> = ["/api/dashboard/plugins/hub", "/api/mcp/servers"]
        requester.beforeAnswering = { path in
            guard holding.remove(path) != nil else { return }
            await withCheckedContinuation { held.append($0) }
        }

        // Pull to refresh, then flip each switch before the refresh answers.
        let plugins = Task { await store.loadPlugins() }
        let connectors = Task { await store.loadConnectors() }
        while held.count < 2 { await Task.yield() }
        try await store.setPluginEnabled(store.plugins[0], enabled: true)
        try await store.setServerEnabled("linear", enabled: true)
        held.forEach { $0.resume() }
        await plugins.value
        _ = await connectors.value

        XCTAssertTrue(store.plugins[0].isEnabled, "the refresh read the plugin before it was turned on")
        XCTAssertEqual(store.servers.first?.enabled, true, "the refresh read the server before it was turned on")
    }

    /// Every bot changes its own plugins: each change goes to Hermes'
    /// `plugins.manage` for the profile on screen, by the key its own list
    /// gives, never to the dashboard routes that act on the default profile
    /// (Eric, 2026-12-12).
    func testEachProfileChangesItsOwnPlugins() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [["name": "Weather", "source": "git", "runtime_status": "enabled", "path": "/h/profiles/work/plugins/weather-repo"]]],
            "/api/dashboard/plugins/catalog": ["entries": [
                ["name": "weather-repo", "installed": false],
                ["name": "notes", "installed": true],
            ]],
            "plugins.manage list": ["plugins": [[
                "name": "Weather", "key": "tools/weather", "source": "git", "status": "enabled",
                "install_dir": "/h/profiles/work/plugins/weather-repo", "catalog_name": "weather-repo", "update_available": true,
            ]]],
            "plugins.manage toggle": ["ok": true],
            "plugins.manage update": ["ok": true, "restart_required": false],
            "plugins.manage remove": ["ok": true],
            "plugins.manage install": ["ok": true, "plugin_name": "Notes"],
            "/api/analytics/usage": ["tools": [["tool": "terminal", "count": 4]]],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work", plugins: requester.manage)
        await store.loadPlugins()
        let weather = try XCTUnwrap(store.plugins.first)

        // What the bot has from the catalog is its own, not the default's.
        XCTAssertEqual(store.catalogEntry(for: weather)?.name, "weather-repo")
        XCTAssertEqual(store.catalogEntry(for: weather)?.updateAvailable, true)
        XCTAssertEqual(CapabilityPluginFilter.catalog(store.pluginCatalog, query: "").map(\.name), ["notes"])

        requester.calls.removeAll()
        try await store.setPluginEnabled(weather, enabled: false)
        _ = try await store.updatePlugin(weather)
        requester.responses["plugins.manage list"] = ["plugins": [Any]()]
        requester.responses["/api/dashboard/plugins/hub"] = ["plugins": [Any]()]
        try await store.removePlugin(weather)
        XCTAssertEqual(
            CapabilityPluginFilter.catalog(store.pluginCatalog, query: "").map(\.name), ["notes", "weather-repo"],
            "the removed plugin is offered again at once"
        )
        let notes = try XCTUnwrap(store.pluginCatalog.first { $0.name == "notes" })
        _ = try await store.installPlugin(notes)
        let changes = requester.calls.filter { $0.method == "RPC" && $0.path != "plugins.manage list" }
        XCTAssertEqual(changes.map(\.path), ["plugins.manage toggle", "plugins.manage update", "plugins.manage remove", "plugins.manage install"])
        XCTAssertEqual(changes.map { $0.body?["profile"] as? String }, ["work", "work", "work", "work"])
        XCTAssertEqual(changes[0].body?["key"] as? String, "tools/weather", "a switch names the key from the bot's own list")
        XCTAssertEqual(changes[1].body?["name"] as? String, "weather-repo")
        XCTAssertEqual(changes[2].body?["name"] as? String, "weather-repo")
        XCTAssertEqual(changes[3].body?["catalog_name"] as? String, "notes")
        XCTAssertFalse(requester.calls.contains { $0.path.contains("agent-plugins") })
        XCTAssertFalse(
            requester.calls.contains { $0.path == "/api/dashboard/plugins/catalog" },
            "a change leaves the catalog as it is"
        )
        let beforeSettle = requester.calls.count
        await store.settlePluginsNow()
        XCTAssertTrue(
            requester.calls.dropFirst(beforeSettle).contains { $0.path == "/api/dashboard/plugins/hub?profile=work" && $0.method == "GET" },
            "the installed list is read again once Hermes' dashboard lets go of its kept one"
        )

        // Counts already read survive a failed refresh.
        await store.loadToolCalls()
        XCTAssertEqual(store.toolCalls, ["terminal": 4])
        requester.responses["/api/analytics/usage"] = nil
        await store.loadToolCalls()
        XCTAssertEqual(store.toolCalls, ["terminal": 4])
    }

    /// Right after a change Hermes' dashboard answers with the plugin list it
    /// kept from before it: a refresh then leaves the installed list alone,
    /// so a removed plugin doesn't come back, until the read once it lets go.
    func testARefreshBeforeTheSettleReadLeavesTheInstalledList() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [["name": "Weather", "source": "git", "runtime_status": "enabled"]]],
            "/api/dashboard/plugins/catalog": ["entries": [[String: Any]]()],
            "plugins.manage remove": ["ok": true],
        ])
        let store = CapabilitiesStore()
        store.hubSettleDelay = .seconds(600)
        store.configure(requester: requester, profile: "default", plugins: requester.manage)
        await store.loadPlugins()
        try await store.removePlugin(try XCTUnwrap(store.plugins.first))
        requester.calls.removeAll()
        await store.loadPlugins()
        XCTAssertTrue(store.plugins.isEmpty, "Hermes' kept list doesn't bring the removed plugin back")
        XCTAssertFalse(requester.calls.contains { $0.path == "/api/dashboard/plugins/hub" })
    }

    /// A refusal Hermes answers as `ok: false` says why and changes nothing.
    func testAPluginChangeHermesRefusesSaysWhy() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [["name": "Weather", "source": "git", "runtime_status": "enabled"]]],
            "/api/dashboard/plugins/catalog": ["entries": [[String: Any]]()],
            "plugins.manage remove": ["ok": false, "error": "held back"],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default", plugins: requester.manage)
        await store.loadPlugins()
        do {
            try await store.removePlugin(try XCTUnwrap(store.plugins.first))
            XCTFail("Hermes refused it")
        } catch {
            XCTAssertEqual(error as? CapabilitiesStoreError, .declined("held back"))
        }
        XCTAssertEqual(store.plugins.map(\.name), ["Weather"])

        // Only an update may answer that it needs consent: a removal that
        // does is refused, and a refusal with no reason says so plainly.
        requester.responses["plugins.manage remove"] = ["ok": false, "consent_required": true]
        do {
            try await store.removePlugin(try XCTUnwrap(store.plugins.first))
            XCTFail("a removal asking for consent wasn't made")
        } catch {
            XCTAssertEqual(
                error as? CapabilitiesStoreError,
                .declined(AppLocalization.string("Hermes didn't make the change.", table: .bots))
            )
        }
        XCTAssertEqual(store.plugins.map(\.name), ["Weather"])
    }

    /// The catalog shows as soon as it's read: the profile's own list marks
    /// it again when it answers, rather than holding it.
    func testThePluginCatalogDoesntWaitOnTheProfilesList() async {
        let requester = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [[String: Any]]()],
            "/api/dashboard/plugins/catalog": ["entries": [["name": "maps"]]],
            "plugins.manage list": ["plugins": [[
                "name": "Maps", "key": "maps", "source": "git", "status": "enabled",
                "install_dir": "/h/profiles/work/plugins/maps", "catalog_name": "maps",
            ]]],
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work", plugins: requester.manage)
        var held: CheckedContinuation<Void, Never>?
        requester.beforeAnswering = { path in
            guard path == "plugins.manage list", held == nil else { return }
            await withCheckedContinuation { held = $0 }
        }
        let load = Task { await store.loadPlugins() }
        let deadline = Date().addingTimeInterval(5)
        while held == nil || store.pluginCatalog.isEmpty {
            guard Date() < deadline else {
                held?.resume()
                load.cancel()
                return XCTFail("the catalog waited on the profile's own list")
            }
            await Task.yield()
        }
        XCTAssertEqual(store.pluginCatalog.map(\.name), ["maps"])
        XCTAssertFalse(store.pluginCatalogLoading)
        held?.resume()
        await load.value
        XCTAssertEqual(store.pluginCatalog.first?.installed, true, "the profile's own list marks it when it answers")
    }

    /// An install's own read of the profile's list can be overtaken by the
    /// read once Hermes' dashboard lets go of its kept list: whichever wins
    /// lists the plugin, even when Hermes' installed list fails to read.
    func testAnInstallOvertakenByTheSettleReadIsStillListed() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [[String: Any]]()],
            "/api/dashboard/plugins/catalog": ["entries": [["name": "notes"]]],
            "plugins.manage list": ["plugins": [Any]()],
            "plugins.manage install": ["ok": true, "plugin_name": "Notes"],
        ])
        let store = CapabilitiesStore()
        store.hubSettleDelay = .milliseconds(1)
        store.configure(requester: requester, profile: "work", plugins: requester.manage)
        await store.loadPlugins()
        let notes = try XCTUnwrap(store.pluginCatalog.first)
        requester.responses["plugins.manage list"] = ["plugins": [[
            "name": "Notes", "key": "notes", "source": "git", "status": "enabled",
            "install_dir": "/h/profiles/work/plugins/notes", "catalog_name": "notes",
        ]]]
        requester.failures["/api/dashboard/plugins/hub"] = URLError(.timedOut)
        var held: CheckedContinuation<Void, Never>?
        requester.beforeAnswering = { path in
            guard path == "plugins.manage list", held == nil else { return }
            await withCheckedContinuation { held = $0 }
        }
        let install = Task { try await store.installPlugin(notes) }
        let deadline = Date().addingTimeInterval(5)
        while held == nil || store.plugins.isEmpty {
            guard Date() < deadline else {
                held?.resume()
                install.cancel()
                return XCTFail("the settle read's list didn't list the install")
            }
            await Task.yield()
        }
        held?.resume()
        _ = try await install.value
        XCTAssertEqual(store.plugins.map(\.name), ["Notes"])
    }

    /// The bot's own list listing an install doesn't throw out Hermes'
    /// installed list read beside it: that read, newer than the install,
    /// shows as it answers.
    func testAnInstallListedFromTheBotsListLeavesHermesListToLand() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [[String: Any]]()],
            "/api/dashboard/plugins/catalog": ["entries": [["name": "notes"]]],
            "plugins.manage list": ["plugins": [Any]()],
            "plugins.manage install": ["ok": true, "plugin_name": "Notes"],
        ])
        let store = CapabilitiesStore()
        store.hubSettleDelay = .seconds(600)
        store.configure(requester: requester, profile: "work", plugins: requester.manage)
        await store.loadPlugins()
        let notes = try XCTUnwrap(store.pluginCatalog.first)
        requester.responses["plugins.manage list"] = ["plugins": [[
            "name": "Notes", "key": "notes", "source": "git", "status": "enabled",
            "install_dir": "/h/profiles/work/plugins/notes", "catalog_name": "notes",
        ]]]
        // The install's own read of the bot's list fails: the settle read's lists it.
        requester.failures["plugins.manage list"] = URLError(.timedOut)
        _ = try await store.installPlugin(notes)
        XCTAssertTrue(store.plugins.isEmpty)
        requester.failures = [:]

        requester.responses["/api/dashboard/plugins/hub"] = ["plugins": [
            ["name": "Notes", "source": "git", "runtime_status": "enabled"],
            ["name": "Maps", "source": "git", "runtime_status": "enabled"],
        ]]
        var held: CheckedContinuation<Void, Never>?
        requester.beforeAnswering = { path in
            guard path == "/api/dashboard/plugins/hub", held == nil else { return }
            await withCheckedContinuation { held = $0 }
        }
        let settle = Task { await store.settlePluginsNow() }
        let deadline = Date().addingTimeInterval(5)
        while held == nil || store.plugins.isEmpty {
            guard Date() < deadline else {
                held?.resume()
                settle.cancel()
                return XCTFail("the bot's list didn't list the install")
            }
            await Task.yield()
        }
        XCTAssertEqual(store.plugins.map(\.name), ["Notes"], "listed from the bot's own list")
        held?.resume()
        await settle.value
        XCTAssertEqual(store.plugins.map(\.name), ["Maps", "Notes"], "Hermes' fresh list lands")
    }

    /// Each tab opens on the lists it showed last time, kept on the phone,
    /// until Hermes answers (#1533): a read that fails keeps them up, and
    /// Hermes' answer takes their place. A server's command arguments are
    /// never kept. A change made here is kept, and one made to a kept list
    /// reads it again.
    func testEachCapabilitiesTabOpensOnWhatItShowedLastTime() async throws {
        let requester = CapabilityMockRequester(responses: [
            "/api/skills/hub/official": ["skills": [["name": "pdf", "identifier": "official/pdf"]]],
            "/api/analytics/usage": ["tools": [["tool": "terminal", "count": 4]], "daily": [["day": "2026-10-30", "sessions": 3]]],
            "/api/mcp/servers": ["servers": [[
                "name": "linear", "transport": "stdio", "command": "npx", "args": ["linear-mcp", "--token", "lin_api_x"],
                "auth": "header", "enabled": true, "env": ["LINEAR_WORKSPACE": "x"],
            ]]],
            "/api/mcp/catalog": ["entries": [["name": "notion", "auth_type": "oauth"]]],
            "/api/dashboard/plugins/hub": ["plugins": [["name": "Weather", "source": "git", "runtime_status": "disabled"]]],
            "/api/dashboard/plugins/catalog": ["entries": [["name": "maps", "tier": "official"]]],
        ])
        let kept = KeptCapabilityAnswers()
        let dashboardKept = KeptCapabilityAnswers()
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers)
        XCTAssertTrue(store.showsKept.isEmpty, "Nothing kept yet")
        await store.loadOfficialSkills()
        await store.loadToolCalls()
        await store.loadConnectors()
        await store.loadPlugins()

        XCTAssertEqual(kept.saved[CapabilitiesStore.KeptRoute.toolCalls]?.keys.sorted(), ["tools"], "The year's counts alone")
        let keptServer = try XCTUnwrap((kept.saved[CapabilitiesStore.KeptRoute.servers]?["servers"] as? [[String: Any]])?.first)
        XCTAssertNil(keptServer["args"], "A command's arguments can hold a key")
        XCTAssertNil(keptServer["env"])
        let zap = ConnectorServer(name: "zap", transport: "http", url: "https://actions.example:8443/mcp/secret-1/sse?key=x", command: nil, auth: nil, enabled: true, plugin: nil)
        XCTAssertEqual(zap.keptCopy.url, "https://actions.example:8443", "So can an address's path and query")
        XCTAssertEqual(keptServer["sign_in"] as? String, "header", "Not under a name the kept answers take for a credential's")
        XCTAssertNotNil(dashboardKept.saved[CapabilitiesStore.KeptRoute.pluginCatalog], "The same for every profile")
        XCTAssertNil(kept.saved[CapabilitiesStore.KeptRoute.pluginCatalog])

        // The next visit opens on them before Hermes answers.
        let hermes = CapabilityMockRequester(responses: [:])
        let next = CapabilitiesStore()
        next.configure(requester: hermes, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers)
        XCTAssertEqual(next.showsKept, [.officialSkills, .toolCalls, .connectors, .connectorCatalog, .plugins, .pluginCatalog])
        XCTAssertEqual(next.officialSkills.map(\.identifier), ["official/pdf"])
        XCTAssertEqual(next.toolCalls, ["terminal": 4])
        XCTAssertEqual(next.servers.map(\.name), ["linear"])
        XCTAssertEqual(next.servers.first?.auth, "header")
        XCTAssertEqual(next.servers.first?.args, [], "Hermes' answer brings them")
        XCTAssertEqual(next.connectorCatalog.first?.authType, "oauth")
        XCTAssertEqual(next.plugins.map(\.name), ["Weather"])
        XCTAssertEqual(next.pluginCatalog.map(\.name), ["maps"])
        XCTAssertTrue(hermes.calls.isEmpty)

        // Offline too, with no bridge, on the default profile.
        let offline = CapabilitiesStore()
        offline.configure(requester: nil, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers)
        XCTAssertEqual(offline.showsKept, [.officialSkills, .toolCalls, .connectors, .connectorCatalog, .plugins, .pluginCatalog])
        XCTAssertEqual(offline.servers.map(\.name), ["linear"])

        await next.loadConnectors()
        XCTAssertNotNil(next.connectorsError)
        XCTAssertEqual(next.servers.map(\.name), ["linear"], "A read that fails keeps them up")
        XCTAssertTrue(next.showsKept.contains(.connectors))
        await next.probeServers()
        XCTAssertFalse(hermes.calls.contains { $0.path.contains("/test") }, "Kept servers are tested only once Hermes lists them")

        hermes.responses = requester.responses
        hermes.responses["/api/mcp/servers"] = ["servers": [["name": "github", "transport": "http", "url": "https://g", "enabled": true]]]
        await next.loadConnectors()
        XCTAssertEqual(next.servers.map(\.name), ["github"], "Hermes' answer takes their place")
        XCTAssertFalse(next.showsKept.contains(.connectors))

        // A switch flipped on a kept list is kept, and the list read again.
        let third = CapabilitiesStore()
        third.configure(requester: hermes, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers, plugins: hermes.manage)
        hermes.responses["/api/mcp/servers"] = ["servers": [["name": "github", "transport": "http", "url": "https://g", "enabled": false]]]
        hermes.responses["/api/mcp/servers/github/enabled"] = ["ok": true]
        hermes.calls.removeAll()
        try await third.setServerEnabled("github", enabled: false)
        XCTAssertEqual(kept.written, [CapabilitiesStore.KeptRoute.servers])
        XCTAssertTrue(hermes.calls.contains { $0.path == "/api/mcp/servers" && $0.method == "GET" }, "The kept list asks again")
        XCTAssertEqual(third.servers.first?.enabled, false)
        XCTAssertFalse(third.showsKept.contains(.connectors))

        // A plugin's switch on the rows Hermes gave is kept as Hermes took
        // it, with no read again until Hermes' dashboard lets go of its list.
        await third.loadPlugins()
        hermes.responses["plugins.manage toggle"] = ["ok": true]
        hermes.calls.removeAll()
        try await third.setPluginEnabled(third.plugins[0], enabled: true)
        let keptPlugins = kept.saved[CapabilitiesStore.KeptRoute.plugins]?["plugins"] as? [[String: Any]]
        XCTAssertEqual(keptPlugins?.first?["runtime_status"] as? String, "enabled")
        XCTAssertEqual(kept.written.last, CapabilitiesStore.KeptRoute.plugins)
        XCTAssertEqual(hermes.calls.map(\.path), ["plugins.manage toggle"])

        // With nothing kept to change, the switch still counts as a write,
        // so a read asked before it isn't kept after it.
        kept.forget(CapabilitiesStore.KeptRoute.plugins)
        try await third.setPluginEnabled(third.plugins[0], enabled: false)
        XCTAssertNil(kept.saved[CapabilitiesStore.KeptRoute.plugins])
        XCTAssertEqual(kept.noted, [CapabilitiesStore.KeptRoute.plugins])

        // A removal Hermes took is kept, so a read after it that fails
        // doesn't bring the plugin back.
        await third.settlePluginsNow()
        await third.loadPlugins()
        XCTAssertEqual((kept.saved[CapabilitiesStore.KeptRoute.plugins]?["plugins"] as? [Any])?.count, 1)
        hermes.responses["/api/dashboard/plugins/hub"] = nil
        hermes.responses["plugins.manage remove"] = ["ok": true]
        try await third.removePlugin(third.plugins[0])
        XCTAssertEqual((kept.saved[CapabilitiesStore.KeptRoute.plugins]?["plugins"] as? [Any])?.count, 0)

        // A connector install counts as a write to the servers, so a read
        // asked before it isn't kept after it, and marks the kept catalog's
        // entry installed, so when the reads after it fail, the catalog
        // doesn't offer it again next time.
        let notion = try XCTUnwrap(third.connectorCatalog.first { $0.name == "notion" })
        hermes.responses["/api/mcp/catalog/install"] = ["ok": true]
        hermes.responses["/api/mcp/servers"] = nil
        hermes.responses["/api/mcp/catalog"] = nil
        let installed = await third.installConnector(notion, env: [:])
        XCTAssertTrue(installed)
        XCTAssertEqual(kept.noted.last, CapabilitiesStore.KeptRoute.servers)
        XCTAssertEqual(kept.written.last, CapabilitiesStore.KeptRoute.connectorCatalog)
        let reopened = CapabilitiesStore()
        reopened.configure(requester: nil, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers)
        XCTAssertEqual(reopened.connectorCatalog.first { $0.name == "notion" }?.installed, true)
    }

    /// A kept list reads again after a switch Hermes refused, and its
    /// servers are tested once Hermes lists them, after a connector install
    /// or a server's edit too; a plugin update counts as a write, as an
    /// install does.
    func testChangesOnKeptListsReadThemAgain() async throws {
        let github: [String: Any] = ["name": "github", "transport": "http", "url": "https://g", "enabled": true]
        let hermes = CapabilityMockRequester(responses: [
            "/api/mcp/servers": ["servers": [github]],
            "/api/mcp/catalog": ["entries": [["name": "notion", "auth_type": "oauth"]]],
            "/api/dashboard/plugins/hub": ["plugins": [["name": "Weather", "source": "git", "runtime_status": "disabled"]]],
        ])
        let kept = KeptCapabilityAnswers()
        let dashboardKept = KeptCapabilityAnswers()
        let first = CapabilitiesStore()
        first.configure(requester: hermes, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers)
        await first.loadConnectors()
        await first.loadPlugins()

        let store = CapabilitiesStore()
        store.configure(requester: hermes, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers, plugins: hermes.manage)
        XCTAssertEqual(store.showsKept, [.connectors, .connectorCatalog, .plugins], "No plugin catalog was kept")
        hermes.calls.removeAll()
        do {
            try await store.setPluginEnabled(store.plugins[0], enabled: true)
            XCTFail("Hermes refused the switch")
        } catch {}
        XCTAssertTrue(hermes.calls.contains { $0.path == "/api/dashboard/plugins/hub" && $0.method == "GET" }, "The kept plugins ask again")
        XCTAssertFalse(store.showsKept.contains(.plugins))

        hermes.calls.removeAll()
        do {
            try await store.setServerEnabled("github", enabled: false)
            XCTFail("Hermes refused the switch")
        } catch {}
        XCTAssertTrue(hermes.calls.contains { $0.path == "/api/mcp/servers" && $0.method == "GET" }, "The kept servers ask again")
        XCTAssertTrue(hermes.calls.contains { $0.path == "/api/mcp/servers/github/test" && $0.method == "POST" }, "and are tested once Hermes lists them")
        XCTAssertEqual(store.servers.first?.enabled, true)

        let other = CapabilitiesStore()
        other.configure(requester: hermes, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers)
        XCTAssertTrue(other.showsKept.contains(.connectors))
        let notion = try XCTUnwrap(other.connectorCatalog.first { $0.name == "notion" })
        hermes.responses["/api/mcp/catalog/install"] = ["ok": true]
        hermes.responses["/api/mcp/servers"] = ["servers": [github, ["name": "notion", "transport": "http", "url": "https://n", "enabled": true]]]
        hermes.calls.removeAll()
        let installed = await other.installConnector(notion, env: [:])
        XCTAssertTrue(installed)
        XCTAssertEqual(
            hermes.calls.filter { $0.path.hasSuffix("/test") }.map(\.path).sorted(),
            ["/api/mcp/servers/github/test", "/api/mcp/servers/notion/test"],
            "Every server Hermes listed is tested, once"
        )

        hermes.responses["/api/dashboard/plugins/hub"] = nil
        hermes.responses["plugins.manage update"] = ["ok": true]
        let outcome = try await store.updatePlugin(store.plugins[0])
        XCTAssertEqual(outcome, .updated(restartRequired: true))
        XCTAssertEqual(kept.noted.last, CapabilitiesStore.KeptRoute.plugins, "A read asked before the update isn't kept after it")

        let edited = CapabilitiesStore()
        edited.configure(requester: hermes, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers)
        XCTAssertTrue(edited.showsKept.contains(.connectors))
        hermes.responses["/api/config"] = ["mcp_servers": ["github": ["url": "https://g"], "notion": ["url": "https://n"]]]
        hermes.calls.removeAll()
        try await edited.saveServer(original: "github", loaded: ["url": "https://g"], name: "github", entry: ["url": "https://g2"], openedOn: edited.generation)
        let tests = { hermes.calls.filter { $0.path.hasSuffix("/test") }.map(\.path).sorted() }
        let deadline = ContinuousClock.now + .seconds(10)
        while tests().count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(tests(), ["/api/mcp/servers/github/test", "/api/mcp/servers/notion/test"], "After an edit too, in the background")
    }

    /// A plugin's removal, update or install Hermes took is kept in the
    /// plugin catalog too (#1533): the catalog hides an installed entry, so
    /// a removal whose read fails offers the plugin again, now and next time.
    func testPluginChangesKeepTheCatalogsFlags() async throws {
        let hermes = CapabilityMockRequester(responses: [
            "/api/dashboard/plugins/hub": ["plugins": [
                ["name": "Weather", "source": "git", "runtime_status": "enabled"],
                ["name": "Maps", "source": "git", "runtime_status": "enabled"],
            ]],
            "/api/dashboard/plugins/catalog": ["entries": [
                ["name": "Weather", "installed": true],
                ["name": "Maps", "installed": true, "update_available": true],
                ["name": "Notes", "installed": false],
            ]],
        ])
        let kept = KeptCapabilityAnswers()
        let dashboardKept = KeptCapabilityAnswers()
        let store = CapabilitiesStore()
        store.configure(requester: hermes, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers, plugins: hermes.manage)
        await store.loadPlugins()
        let weather = try XCTUnwrap(store.plugins.first { $0.name == "Weather" })
        let maps = try XCTUnwrap(store.plugins.first { $0.name == "Maps" })
        let notes = try XCTUnwrap(store.pluginCatalog.first { $0.name == "Notes" })

        // Hermes takes each change, and every read after it fails.
        hermes.responses["/api/dashboard/plugins/hub"] = nil
        hermes.responses["/api/dashboard/plugins/catalog"] = nil
        hermes.responses["plugins.manage remove"] = ["ok": true]
        try await store.removePlugin(weather)
        XCTAssertEqual(
            CapabilityPluginFilter.catalog(store.pluginCatalog, query: "").map(\.name), ["Notes", "Weather"],
            "The removed plugin is offered again at once"
        )
        hermes.responses["plugins.manage update"] = ["ok": true]
        _ = try await store.updatePlugin(maps)
        XCTAssertEqual(store.pluginCatalog.first { $0.name == "Maps" }?.updateAvailable, false)
        hermes.responses["plugins.manage install"] = ["plugin_name": "Notes"]
        _ = try await store.installPlugin(notes)
        XCTAssertEqual(
            store.pluginCatalog.first { $0.name == "Notes" }?.installed, true,
            "The catalog shown takes the install at once, the default profile's marks standing without its own list"
        )
        XCTAssertEqual(dashboardKept.written.filter { $0 == CapabilitiesStore.KeptRoute.pluginCatalog }.count, 3)

        let next = CapabilitiesStore()
        next.configure(requester: nil, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers)
        XCTAssertEqual(next.plugins.map(\.name), ["Maps"])
        XCTAssertEqual(
            CapabilityPluginFilter.catalog(next.pluginCatalog, query: "").map(\.name), ["Weather"],
            "Next time the removed plugin is offered and the installed one isn't"
        )
        XCTAssertEqual(next.pluginCatalog.first { $0.name == "Maps" }?.updateAvailable, false)
    }

    /// A catalog shown from its kept copy asks again when its tab next
    /// shows if its read fails while the list's answers, until a read of it
    /// answers (#1533).
    func testAKeptCatalogWhoseReadFailsAsksAgain() async {
        let hermes = CapabilityMockRequester(responses: [
            "/api/mcp/servers": ["servers": [["name": "github", "transport": "http", "url": "https://g", "enabled": true]]],
            "/api/mcp/catalog": ["entries": [["name": "notion", "auth_type": "oauth"]]],
            "/api/dashboard/plugins/hub": ["plugins": [["name": "Weather", "source": "git", "runtime_status": "enabled"]]],
            "/api/dashboard/plugins/catalog": ["entries": [["name": "Maps", "installed": false]]],
        ])
        let kept = KeptCapabilityAnswers()
        let dashboardKept = KeptCapabilityAnswers()
        let first = CapabilitiesStore()
        first.configure(requester: hermes, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers)
        await first.loadConnectors()
        await first.loadPlugins()

        hermes.failures["/api/mcp/catalog"] = URLError(.timedOut)
        hermes.failures["/api/dashboard/plugins/catalog"] = URLError(.timedOut)
        let store = CapabilitiesStore()
        store.configure(requester: hermes, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers)
        await store.loadConnectors()
        await store.loadPlugins()
        XCTAssertEqual(store.showsKept, [.connectorCatalog, .pluginCatalog], "The lists are Hermes' now, the catalogs still the kept ones")
        XCTAssertEqual(store.connectorCatalog.map(\.name), ["notion"])
        XCTAssertEqual(store.pluginCatalog.map(\.name), ["Maps"])

        hermes.failures = [:]
        await store.loadConnectors()
        await store.loadPlugins()
        XCTAssertTrue(store.showsKept.isEmpty, "Hermes' catalogs take the kept ones' place")
    }

    /// A change Hermes took while the profile or dashboard switched is kept
    /// for the one it was made on, never the one switched to, so that
    /// profile opens on it next time, offline too (#1533).
    func testAChangeLandingAfterASwitchIsKeptForItsOwnProfile() async throws {
        let hermes = CapabilityMockRequester(responses: [
            "/api/mcp/servers": ["servers": [
                ["name": "github", "transport": "http", "url": "https://g", "enabled": true],
                ["name": "linear", "transport": "http", "url": "https://l", "enabled": true],
            ]],
            "/api/mcp/catalog": ["entries": [["name": "github", "installed": true]]],
            "/api/dashboard/plugins/hub": ["plugins": [["name": "Weather", "source": "git", "runtime_status": "disabled"]]],
            "/api/dashboard/plugins/catalog": ["entries": [["name": "Weather", "installed": true]]],
            "/api/mcp/servers/github": ["ok": true],
            "/api/mcp/servers/linear/enabled": ["ok": true],
            "plugins.manage remove": ["ok": true],
        ])
        let kept = KeptCapabilityAnswers()
        let dashboardKept = KeptCapabilityAnswers()
        let work = CapabilityMockRequester(responses: [:])
        let elsewhere = KeptCapabilityAnswers()
        let store = CapabilitiesStore()
        func open(_ requester: CapabilityMockRequester?) {
            store.configure(requester: requester, profile: "default", answers: kept.answers, dashboardAnswers: dashboardKept.answers, plugins: requester?.manage)
        }
        // Hermes answers the change once the store has switched away.
        func switching(at route: String) {
            open(hermes)
            hermes.beforeAnswering = { path in
                guard path == route else { return }
                store.configure(requester: work, profile: "work", answers: elsewhere.answers, dashboardAnswers: elsewhere.answers)
            }
        }
        open(hermes)
        await store.loadConnectors()
        await store.loadPlugins()

        switching(at: "/api/mcp/servers/github")
        try await store.removeServer("github")
        switching(at: "/api/mcp/servers/linear/enabled")
        try await store.setServerEnabled("linear", enabled: false)
        switching(at: "plugins.manage remove")
        try await store.removePlugin(store.plugins[0])
        XCTAssertEqual(store.profile, "work")
        XCTAssertTrue(store.servers.isEmpty && store.plugins.isEmpty, "The profile switched to shows none of it")
        XCTAssertTrue(elsewhere.saved.isEmpty && elsewhere.written.isEmpty && elsewhere.noted.isEmpty, "nor keeps any")
        XCTAssertTrue(work.calls.isEmpty)

        hermes.beforeAnswering = nil
        open(nil)
        XCTAssertEqual(store.servers.map(\.name), ["linear"])
        XCTAssertEqual(store.servers.first?.enabled, false)
        XCTAssertEqual(store.connectorCatalog.first?.installed, false)
        XCTAssertTrue(store.plugins.isEmpty)
        XCTAssertEqual(store.pluginCatalog.first?.installed, false)
    }

    /// A skill's page, a catalog skill's and a toolset's open on what they
    /// showed last time on the dashboard and profile, each page's of many,
    /// and a read that fails leaves it kept (#1533).
    func testEachCapabilityPageOpensOnWhatItShowedLastTime() async throws {
        let hermes = CapabilityMockRequester(responses: [
            "/api/skills/content": ["content": "---\nname: pdf\n---\nRead PDFs."],
            "/api/skills/hub/preview": ["skill_md": "---\nname: maps\n---\nDraw maps."],
            "/api/tools/toolsets/web/config": ["has_category": true, "providers": [[
                "name": "Firecrawl", "is_active": true, "status": "needs_keys",
                "env_vars": [["key": "FIRECRAWL_API_KEY", "prompt": "Firecrawl key", "is_set": false]],
            ]]],
            "/api/tools/terminal/backends": ["backends": [["name": "docker", "label": "Docker", "active": true, "status": "ready"]]],
        ])
        let kept = KeptCapabilityAnswers()
        let store = CapabilitiesStore()
        store.configure(requester: hermes, profile: "default", answers: kept.answers)
        _ = try await store.skillContent(name: "pdf")
        _ = try await store.skillPreview(identifier: "official/maps")
        _ = try await store.toolsetConfig(name: "web")
        _ = try await store.terminalBackends()

        XCTAssertEqual(Set(kept.saved.keys), [
            CapabilitiesStore.KeptRoute.page("/api/skills/content?name=pdf"),
            CapabilitiesStore.KeptRoute.page("/api/skills/hub/preview?identifier=official%2Fmaps"),
            CapabilitiesStore.KeptRoute.page("/api/tools/toolsets/web/config"),
            CapabilitiesStore.KeptRoute.terminalBackends,
        ])

        // The next visit opens on them before Hermes answers.
        let offline = CapabilityMockRequester(responses: [:])
        offline.failures = [
            "/api/skills/content": URLError(.notConnectedToInternet),
            "/api/tools/toolsets/web/config": URLError(.notConnectedToInternet),
        ]
        let next = CapabilitiesStore()
        next.configure(requester: offline, profile: "default", answers: kept.answers)
        XCTAssertEqual(next.keptSkillContent(name: "pdf").map(SkillFrontmatter.parse)?.body, "Read PDFs.")
        XCTAssertNil(next.keptSkillContent(name: "docx"), "Another skill's page")
        XCTAssertEqual(next.keptSkillPreview(identifier: "official/maps").map(SkillFrontmatter.parse)?.body, "Draw maps.")
        let config = try XCTUnwrap(next.keptToolsetConfig(name: "web"))
        XCTAssertEqual(config.providers.map(\.name), ["Firecrawl"])
        XCTAssertEqual(config.providers.first?.envVars.map(\.key), ["FIRECRAWL_API_KEY"])
        XCTAssertEqual(next.keptTerminalBackends()?.map(\.name), ["docker"])
        XCTAssertTrue(offline.calls.isEmpty)

        _ = try? await next.skillContent(name: "pdf")
        _ = try? await next.toolsetConfig(name: "web")
        XCTAssertNotNil(next.keptSkillContent(name: "pdf"), "A read that fails leaves it kept")
        XCTAssertNotNil(next.keptToolsetConfig(name: "web"))
    }

    /// The image backend's models come from the plugin, which names an env
    /// var overriding the pick; a pick goes through it and is kept as
    /// Hermes holds it. A plugin without the route falls back to Hermes'
    /// own, for the read and the pick alike.
    func testImageModelsReadAndPickThroughThePluginThenHermes() async throws {
        let models: [[String: Any]] = [
            ["id": "grok-imagine-image", "display": "Grok Imagine", "speed": "~5s", "price": "$0.02"],
            ["id": "grok-imagine-image-pro", "display": "", "strengths": "Higher fidelity"],
        ]
        let hermes = CapabilityMockRequester(responses: [
            "/api/plugins/conduit_push/media-models/image_gen": [
                "has_models": true, "plugin": "xai", "models": models, "current": "grok-imagine-image",
                "default": "grok-imagine-image", "override": ["env": "XAI_IMAGE_MODEL", "model": "grok-imagine-image"],
            ],
            "/api/tools/toolsets/image_gen/models": [
                "has_models": true, "plugin": "xai", "models": models, "current": "grok-imagine-image",
                "default": "grok-imagine-image",
            ],
            "/api/tools/toolsets/image_gen/model": ["ok": true],
        ])
        let kept = KeptCapabilityAnswers()
        let store = CapabilitiesStore()
        store.configure(requester: hermes, profile: "second", answers: kept.answers)

        let shown = try await store.toolsetModels(name: "image_gen")
        XCTAssertTrue(shown.hasModels)
        XCTAssertEqual(shown.models.map(\.display), ["Grok Imagine", "grok-imagine-image-pro"], "No name, its id")
        XCTAssertEqual(shown.models.first?.facts, "~5s · $0.02")
        XCTAssertEqual(shown.override, ToolsetModels.Override(env: "XAI_IMAGE_MODEL", model: "grok-imagine-image"))
        XCTAssertEqual(hermes.calls.last?.path, "/api/plugins/conduit_push/media-models/image_gen?profile=second")

        hermes.responses["/api/plugins/conduit_push/media-models/image_gen"] = ["ok": true]
        try await store.selectToolsetModel(toolset: "image_gen", model: "grok-imagine-image-pro")
        XCTAssertEqual(hermes.calls.last?.method, "PUT")
        XCTAssertEqual(hermes.calls.last?.body?["model"] as? String, "grok-imagine-image-pro")
        XCTAssertEqual(store.keptToolsetModels(name: "image_gen")?.current, "grok-imagine-image-pro")

        // An older plugin: Hermes' routes answer.
        hermes.failures["/api/plugins/conduit_push/media-models/image_gen"] =
            DashboardTicketBridgeError.http(status: 404, detail: "Not Found")
        let fallback = try await store.toolsetModels(name: "image_gen")
        XCTAssertNil(fallback.override)
        XCTAssertEqual(hermes.calls.last?.path, "/api/tools/toolsets/image_gen/models?profile=second")
        try await store.selectToolsetModel(toolset: "image_gen", model: "grok-imagine-image")
        XCTAssertEqual(hermes.calls.last?.path.hasPrefix("/api/tools/toolsets/image_gen/model"), true)
        XCTAssertEqual(hermes.calls.last?.body?["model"] as? String, "grok-imagine-image")

        // Any other failure is the answer's own.
        hermes.failures["/api/plugins/conduit_push/media-models/image_gen"] =
            DashboardTicketBridgeError.http(status: 400, detail: "xai has no model 'x'")
        do {
            try await store.selectToolsetModel(toolset: "image_gen", model: "x")
            XCTFail("A refused pick throws")
        } catch {}
        XCTAssertEqual(store.keptToolsetModels(name: "image_gen")?.current, "grok-imagine-image")
    }

    /// A backend, terminal or key change Hermes took changes the page's
    /// kept answer as Hermes now holds it, so the page shows the change
    /// next time and should the read after it fail. A change that fails,
    /// or one on a page with nothing kept, makes nothing up (#1533).
    func testAPageChangeHermesTookIsKeptAsHermesHoldsIt() async throws {
        let hermes = CapabilityMockRequester(responses: [
            "/api/tools/toolsets/web/config": [
                "has_category": true,
                "active_search_backend": "firecrawl",
                "active_extract_backend": "firecrawl",
                "search_via_nous": true,
                "extract_via_nous": true,
                "providers": [
                    ["name": "Nous Subscription", "managed_nous_feature": "web", "web_backend": "firecrawl", "status": "ready"],
                    [
                        "name": "Firecrawl", "web_backend": "firecrawl", "status": "needs_keys",
                        "env_vars": [["key": "FIRECRAWL_API_KEY", "prompt": "", "is_set": false]],
                    ],
                    [
                        "name": "Tavily", "web_backend": "tavily", "status": "needs_keys",
                        "env_vars": [["key": "TAVILY_API_KEY", "prompt": "", "is_set": false]],
                    ],
                ],
            ],
            "/api/tools/toolsets/image_gen/config": ["has_category": true, "active_provider": "FAL", "providers": [
                ["name": "FAL", "is_active": true, "status": "ready"],
                ["name": "OpenAI", "is_active": false, "status": "ready"],
            ]],
            "/api/tools/terminal/backends": ["backends": [
                ["name": "local", "label": "Local", "active": true, "status": "ready"],
                ["name": "docker", "label": "Docker", "active": false, "status": "ready"],
            ]],
            "/api/tools/toolsets/web/provider": ["needs_nous_auth": false],
            "/api/tools/toolsets/image_gen/provider": [:],
            "/api/tools/toolsets/tts/provider": [:],
            "/api/tools/terminal/backend": [:],
            "/api/env": [:],
        ])
        let kept = KeptCapabilityAnswers()
        let store = CapabilitiesStore()
        store.configure(requester: hermes, profile: "default", answers: kept.answers)
        let shownWeb = try await store.toolsetConfig(name: "web")
        let shownImage = try await store.toolsetConfig(name: "image_gen")
        let shownBackends = try await store.terminalBackends()

        _ = try await store.selectProvider(toolset: "image_gen", provider: "OpenAI")
        _ = try await store.selectProvider(toolset: "web", provider: "Tavily", capability: "search")
        _ = try await store.selectProvider(toolset: "web", provider: "Firecrawl", capability: "extract")
        try await store.selectTerminalBackend("docker")
        try await store.saveKey("FIRECRAWL_API_KEY", value: "typed-key", toolset: "web")

        let image = try XCTUnwrap(store.keptToolsetConfig(name: "image_gen"))
        XCTAssertEqual(image.activeProvider, "OpenAI")
        XCTAssertEqual(image.providers.filter(\.isActive).map(\.name), ["OpenAI"])
        let web = try XCTUnwrap(store.keptToolsetConfig(name: "web"))
        let nous = try XCTUnwrap(web.providers.first { $0.name == "Nous Subscription" })
        let firecrawl = try XCTUnwrap(web.providers.first { $0.name == "Firecrawl" })
        let tavily = try XCTUnwrap(web.providers.first { $0.name == "Tavily" })
        XCTAssertTrue(web.serves("search", provider: tavily))
        XCTAssertFalse(web.serves("search", provider: nous))
        XCTAssertTrue(web.serves("extract", provider: firecrawl), "Its own key, not managed Nous on the same backend")
        XCTAssertFalse(web.serves("extract", provider: nous))
        XCTAssertEqual(firecrawl.envVars.map(\.isSet), [true])
        XCTAssertEqual(tavily.envVars.map(\.isSet), [false])
        XCTAssertEqual(store.keptTerminalBackends()?.filter(\.active).map(\.name), ["docker"])
        XCTAssertEqual(Set(kept.written), [
            CapabilitiesStore.KeptRoute.page("/api/tools/toolsets/image_gen/config"),
            CapabilitiesStore.KeptRoute.page("/api/tools/toolsets/web/config"),
            CapabilitiesStore.KeptRoute.terminalBackends,
        ])
        XCTAssertFalse(String(describing: kept.saved).contains("typed-key"), "Never the key itself")
        // The page shows each change itself, as the kept answer holds it,
        // so it shows on a page with nothing kept too.
        XCTAssertEqual(shownImage.choosing("OpenAI", capability: nil), image)
        XCTAssertEqual(
            shownWeb.choosing("Tavily", capability: "search").choosing("Firecrawl", capability: "extract")
                .settingKey("FIRECRAWL_API_KEY"),
            web
        )
        XCTAssertEqual(TerminalBackendOption.choosing("docker", in: shownBackends), store.keptTerminalBackends())

        // A change that fails keeps nothing.
        hermes.failures["PUT /api/tools/terminal/backend"] = URLError(.notConnectedToInternet)
        try? await store.selectTerminalBackend("local")
        XCTAssertEqual(store.keptTerminalBackends()?.filter(\.active).map(\.name), ["docker"])

        // A page with nothing kept isn't made up, only noted for its next read.
        _ = try await store.selectProvider(toolset: "tts", provider: "Edge")
        XCTAssertNil(store.keptToolsetConfig(name: "tts"))
        XCTAssertEqual(kept.noted, [CapabilitiesStore.KeptRoute.page("/api/tools/toolsets/tts/config")])
    }

    /// A plugins read cut off by leaving the tab says nothing failed, and
    /// the tab asks again when it next shows.
    func testACancelledPluginsReadIsNoFailure() async {
        let hermes = CapabilityMockRequester(responses: ["/api/dashboard/plugins/catalog": ["entries": [[String: Any]]()]])
        hermes.failures["/api/dashboard/plugins/hub"] = CancellationError()
        let store = CapabilitiesStore()
        store.configure(requester: hermes, profile: "default")

        await store.loadPlugins()

        XCTAssertNil(store.pluginsError)
        XCTAssertFalse(store.pluginsLoaded)
    }
}

@MainActor
private final class CapabilityMockRequester: DashboardJSONRequester {
    struct Call {
        let path: String
        let method: String
        var body: [String: Any]? = nil
    }

    var responses: [String: [String: Any]]
    /// Paths ("/api/x", or "PUT /api/x" for one method) that fail with
    /// this error instead of answering.
    var failures: [String: Error] = [:]
    var calls: [Call] = []
    /// Runs before each answer, which is read when the request is made: a
    /// test can hold a request here.
    var beforeAnswering: (@MainActor (_ path: String) async -> Void)?

    init(responses: [String: [String: Any]]) {
        self.responses = responses
    }

    /// Hermes' plugin actions (`plugins.manage`), answered as the route
    /// `plugins.manage <action>` and recorded as an `RPC` call with their
    /// params.
    var manage: CapabilitiesStore.PluginManager {
        { action, profile, params in
            var params = params
            params["action"] = action
            params["profile"] = profile
            return try await self.requestJSON(path: "plugins.manage \(action)", method: "RPC", body: params, timeoutMilliseconds: 0, maxResponseBytes: 0)
        }
    }

    func requestJSON(
        path: String,
        method: String,
        body: [String: Any]?,
        timeoutMilliseconds: Int,
        maxResponseBytes: Int
    ) async throws -> [String: Any] {
        calls.append(Call(path: path, method: method, body: body))
        let bare = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let response = responses[bare]
        await beforeAnswering?(bare)
        // As the dashboard bridge does: a cancelled caller gets no answer.
        try Task.checkCancellation()
        if let failure = failures["\(method) \(bare)"] ?? failures[bare] { throw failure }
        guard let response else {
            // A plugin without its catalog copy has no such route, and the
            // store reads Hermes' own.
            if bare == CapabilitiesStore.KeptRoute.keptPluginCatalog {
                throw DashboardTicketBridgeError.http(status: 404, detail: "Not Found")
            }
            throw URLError(.fileDoesNotExist)
        }
        return response
    }
}

/// A page's answers kept on the phone, as AppState keeps them, and the
/// routes a change made there kept.
@MainActor
private final class KeptCapabilityAnswers {
    private(set) var saved: [String: [String: Any]] = [:]
    private(set) var written: [String] = []
    /// Routes a change wrote to with nothing kept for them.
    private(set) var noted: [String] = []

    var answers: KeptAnswers {
        KeptAnswers(
            kept: { route in self.saved[route] },
            keep: { route, writes, read in
                let answer = try await read()
                self.saved[route] = answer
                if writes { self.written.append(route) }
                return answer
            },
            noteWrite: { route in self.noted.append(route) }
        )
    }

    func forget(_ route: String) {
        saved[route] = nil
    }
}
