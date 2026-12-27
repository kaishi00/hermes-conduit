//
//  SkillHubTests.swift
//  ConduitTests
//
//  Browse Skill Hub: what Conduit reads from Hermes' hub routes (sources,
//  search, scan) and what the store asks for.
//

import XCTest
@testable import Conduit

@MainActor
final class SkillHubTests: XCTestCase {
    func testTheSourcesAnswerReadsAsHermesSendsIt() {
        let hub = SkillHubSnapshot([
            "sources": [
                ["id": "official", "label": "Official (Nous)", "searchable": true],
                ["id": "hermes-index", "label": "Hermes Index", "available": true, "searchable": true],
                ["id": "github", "label": "GitHub", "rate_limited": true, "searchable": false]
            ],
            "index_available": true,
            "featured": [
                ["name": "pdf", "identifier": "skills-sh/anthropics/pdf", "description": "PDFs", "source": "skills-sh", "trust_level": "trusted", "repo": "anthropics/skills", "tags": ["docs", 3]],
                ["name": "pdf again", "identifier": "skills-sh/anthropics/pdf"],
                ["name": "---", "identifier": "clawhub/someone/weather", "source": "clawhub"],
                ["description": "no name or identifier"]
            ],
            "installed": ["skills-sh/anthropics/pdf": ["name": "pdf", "trust_level": "trusted"], "github/x/y": [:]]
        ])
        XCTAssertTrue(hub.indexAvailable)
        XCTAssertEqual(hub.sources.map(\.id), ["official", "hermes-index", "github"])
        XCTAssertEqual(hub.searchableSources.map(\.id), ["official", "hermes-index"], "A source the index covers isn't searched on its own")
        XCTAssertTrue(hub.sources[2].rateLimited)
        XCTAssertEqual(hub.featured.map(\.identifier), ["skills-sh/anthropics/pdf", "clawhub/someone/weather"], "First of each identifier, rows without one dropped")
        XCTAssertEqual(hub.featured[0].tags, ["docs"])
        XCTAssertEqual(hub.featured[0].trustLevel, "trusted")
        XCTAssertEqual(hub.featured[1].name, "weather", "A stray front-matter delimiter reads as the identifier's last part")
        XCTAssertEqual(hub.featured[1].trustLevel, "community")
        XCTAssertEqual(hub.installed, ["skills-sh/anthropics/pdf": "pdf", "github/x/y": "github/x/y"])
    }

    func testASkillsSourcePageIsAWebAddressOnly() {
        XCTAssertEqual(HubSkill(name: "a", identifier: "a", repo: "anthropics/skills").repoURL?.absoluteString, "https://github.com/anthropics/skills")
        XCTAssertEqual(HubSkill(name: "a", identifier: "a", repo: "https://gitlab.com/x/y").repoURL?.absoluteString, "https://gitlab.com/x/y")
        XCTAssertNil(HubSkill(name: "a", identifier: "a", repo: "javascript:alert(1)").repoURL)
        XCTAssertNil(HubSkill(name: "a", identifier: "a", repo: "file:///etc/passwd").repoURL)
        XCTAssertNil(HubSkill(name: "a", identifier: "a", repo: "a/b/c").repoURL)
        XCTAssertNil(HubSkill(name: "a", identifier: "a").repoURL)
    }

    func testTheScanReadsWorstFirst() {
        let scan = SkillHubScan([
            "verdict": "warn",
            "summary": "2 findings",
            "policy": "ask",
            "policy_reason": "Community skill with findings",
            "findings": [
                ["severity": "low", "category": "style", "file": "SKILL.md", "description": "Long line"],
                ["severity": "HIGH", "category": "exfiltration", "file": "run.sh", "line": 12, "description": "Sends files out"],
                "not a finding"
            ]
        ])
        XCTAssertEqual(scan.policy, .ask)
        XCTAssertEqual(scan.policyReason, "Community skill with findings")
        XCTAssertEqual(scan.findings.map(\.severity), ["high", "low"])
        XCTAssertEqual(scan.findings[0].location, "run.sh:12")
        XCTAssertEqual(scan.findings[1].location, "SKILL.md")
        XCTAssertEqual(SkillHubScan(["policy": "block"]).policy, .block)
        XCTAssertEqual(SkillHubScan(["policy": "whatever"]).policy, .ask, "An answer Conduit doesn't know asks first")
    }

    func testTheSearchAsksHermesAndReadsWhatIsInstalled() async throws {
        let requester = SkillHubRequester(responses: [
            "/api/skills/hub/sources": ["sources": [["id": "official", "label": "Official (Nous)"]], "installed": [:]],
            "/api/skills/hub/search": [
                "results": [["name": "git", "identifier": "github/a/git", "source": "github", "trust_level": "community"]],
                "timed_out": ["clawhub"],
                "installed": ["github/a/git": ["name": "git"]]
            ]
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        await store.loadSkillHub()
        XCTAssertEqual(store.skillHub?.sources.first?.label, "Official (Nous)")

        let results = try await store.searchSkillHub("git tools", source: "github")
        XCTAssertEqual(results.results.map(\.identifier), ["github/a/git"])
        XCTAssertEqual(results.timedOut, ["clawhub"])
        XCTAssertEqual(store.hubInstalled, ["github/a/git": "git"], "A search's answer says what's installed now")
        let path = try XCTUnwrap(requester.paths.last)
        XCTAssertTrue(path.hasPrefix("/api/skills/hub/search?"))
        XCTAssertTrue(path.contains("q=git%20tools"))
        XCTAssertTrue(path.contains("source=github"))
        XCTAssertTrue(path.contains("limit=50"))
        XCTAssertTrue(path.contains("profile=work"), "The search is the profile's")
    }

    func testASearchMarksInstalledSkillsWhenTheSourcesReadFailed() async throws {
        let requester = SkillHubRequester(responses: [
            "/api/skills/hub/search": ["results": [["identifier": "github/a/git"]], "installed": ["github/a/git": ["name": "git"]]]
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        await store.loadSkillHub()
        XCTAssertNil(store.skillHub)
        _ = try await store.searchSkillHub("git")
        XCTAssertEqual(store.hubInstalled, ["github/a/git": "git"])
    }

    func testAHermesWithoutTheHubOffersNone() async {
        let requester = SkillHubRequester(responses: [:])
        requester.failure = DashboardTicketBridgeError.http(status: 404, detail: "Not Found")
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        await store.loadSkillHub()
        XCTAssertTrue(store.skillHubMissing)
        XCTAssertNil(store.skillHub)
        XCTAssertNil(store.skillHubError)
    }

    func testAProfileThatIsGoneIsNotAHermesWithoutTheHub() async {
        let requester = SkillHubRequester(responses: [:])
        requester.failure = DashboardTicketBridgeError.http(status: 404, detail: "Profile 'work' does not exist.")
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "work")
        await store.loadSkillHub()
        XCTAssertFalse(store.skillHubMissing)
        XCTAssertNotNil(store.skillHubError)
    }

    func testAFailedReadKeepsTheHubShown() async {
        let requester = SkillHubRequester(responses: ["/api/skills/hub/sources": ["sources": [["id": "github", "label": "GitHub"]]]])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default")
        await store.loadSkillHub()
        requester.failure = URLError(.timedOut)
        await store.loadSkillHub()
        XCTAssertEqual(store.skillHub?.sources.map(\.id), ["github"])
        XCTAssertNotNil(store.skillHubError)
        XCTAssertFalse(store.skillHubMissing)
    }

    // MARK: - Check for Updates (hub skills and plugins)

    /// `plugins.manage` `check` as Hermes answers it (a4059445, captured from
    /// its own code): a check row is named by the plugin's folder, and the
    /// installed rows are `list`'s (`status`, `install_dir`), not the
    /// dashboard hub's.
    private static let pluginCheck: [String: Any] = {
        func row(_ name: String, _ kind: String, _ available: Any, fixing: Any = NSNull(), reason: String = "") -> [String: Any] {
            ["name": name, "class": kind, "current": "a1", "latest": "b2", "update_available": available,
             "needs_fixing": fixing, "min_hermes": NSNull(), "reason": reason]
        }
        func installed(_ name: String, folder: String, source: String = "git") -> [String: Any] {
            ["name": name, "key": name, "version": "1.0.0", "description": "", "source": source, "status": "enabled",
             "install_dir": "/home/me/.hermes/plugins/\(folder)"]
        }
        return [
            "check_results": [
                row("conduit_push", "git", true),
                row("gone", "git", NSNull(), reason: "ls-remote failed: fatal: '/nowhere' does not appear to be a git repository\nfatal: Could not read"),
                row("handmade", "manual", NSNull(), reason: "no provenance; not auto-updatable"),
                row("moved", "git", NSNull(), fixing: "update_url mismatch"),
                row("notes", "git", false),
                row("weather-repo", "git", true),
                row("maps", "catalog", true),
                "not a row"
            ] as [Any],
            "plugins": [
                installed("conduit_push", folder: "conduit_push"), installed("gone", folder: "gone"),
                installed("handmade", folder: "handmade", source: "user"), installed("moved", folder: "moved"),
                installed("notes", folder: "notes"), installed("weather", folder: "weather-repo"), installed("maps", folder: "maps")
            ]
        ]
    }()

    private func store(_ requester: SkillHubRequester) -> CapabilitiesStore {
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default", plugins: requester.manage)
        return store
    }

    private func found(_ store: CapabilitiesStore, file: StaticString = #filePath, line: UInt = #line) throws -> PluginUpdateCheck {
        guard case .found(let check) = store.pluginCheck else {
            XCTFail("expected an answer, got \(String(describing: store.pluginCheck))", file: file, line: line)
            throw CancellationError()
        }
        return check
    }

    func testThePluginCheckListsWhatConduitCanUpdateAndWhatHermesCouldNotCheck() async throws {
        let requester = SkillHubRequester(responses: ["plugins.manage check": Self.pluginCheck])
        let store = store(requester)
        await store.checkPluginUpdates()
        let check = try found(store)
        XCTAssertEqual(check.updates.map(\.name), ["weather", "maps"], "the Conduit plugin keeps its own page")
        XCTAssertEqual(check.updates.map(\.plugin.folderName), ["weather-repo", "maps"], "Hermes updates a plugin by its folder")
        XCTAssertEqual(check.problems.map(\.name), ["gone", "moved"], "a failed check is said, one made by hand isn't a failure")
        XCTAssertEqual(check.problems.first?.reason, "ls-remote failed: fatal: '/nowhere' does not appear to be a git repository")
        XCTAssertEqual(store.pluginRecords?.rows.first { $0.name == "weather" }?.isEnabled, true)
        XCTAssertEqual(requester.paths, ["plugins.manage check"], "a check changes nothing")
        XCTAssertNil(PluginUpdateCheck([:]), "an answer without a check isn't an up-to-date one")
    }

    func testAHermesWithoutThePluginCheckSaysToUpdateIt() async {
        for code in [4017, HermesClient.methodNotFoundCode] {
            let requester = SkillHubRequester(responses: [:])
            requester.failure = RpcError(code: code, message: "unknown plugins action: check")
            let store = store(requester)
            await store.checkPluginUpdates()
            XCTAssertEqual(store.pluginCheck, .failed(AppLocalization.string("Update Hermes to check plugins for updates.", table: .bots)))
        }
    }

    func testOneHalfOfTheCheckFailingKeepsTheOther() async throws {
        let requester = SkillHubRequester(responses: ["plugins.manage check": Self.pluginCheck])
        requester.failures["/api/skills/hub/updates"] = DashboardTicketBridgeError.http(status: 502, detail: "Update check failed")
        let store = store(requester)
        await store.checkForUpdates()
        guard case .failed = store.hubSkillUpdates else { return XCTFail("the hub's failure is shown") }
        XCTAssertEqual(try found(store).updates.count, 2)
        XCTAssertFalse(store.checkingForUpdates)
    }

    func testThePluginCheckDoesNotWaitForConfigSaves() async throws {
        let requester = SkillHubRequester(responses: ["plugins.manage check": Self.pluginCheck])
        let store = store(requester)
        var release: CheckedContinuation<Void, Never>?
        let save = Task { @MainActor in
            _ = try? await ProfileConfigWriteQueue.runThrowing { @MainActor in
                await withCheckedContinuation { release = $0 }
                return true
            }
        }
        while release == nil { await Task.yield() }
        let check = Task { await store.checkPluginUpdates() }
        let deadline = Date().addingTimeInterval(5)
        while store.pluginCheck == nil || store.pluginCheck == .checking, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let answered = store.pluginCheck
        release?.resume()
        await save.value
        await check.value
        guard case .found = answered else { return XCTFail("the check waited for a save") }
    }

    func testEachPluginKeepsHowItsOwnUpdateWent() async throws {
        let requester = SkillHubRequester(responses: ["plugins.manage check": [
            "check_results": ["good", "widened", "broken", "scanned"].map { ["name": $0, "class": "git", "update_available": true] },
            "plugins": [[String: Any]]()
        ]])
        requester.answer = { path, body in
            guard path == "plugins.manage update" else { return nil }
            switch body?["name"] as? String {
            case "widened" where body?["accept_capabilities"] as? Bool != true:
                return ["ok": false, "consent_required": true, "delta_lines": ["Adds a tool"]]
            case "broken": throw RpcError(code: 4021, message: "git pull failed")
            case "scanned": return ["ok": false, "scan_blocked": true, "error": "The security scan blocked it"]
            default: return ["ok": true, "unchanged": false, "restart_required": false]
            }
        }
        let store = store(requester)
        await store.checkPluginUpdates()
        let updates = try found(store).updates
        await store.updatePlugins(updates)
        XCTAssertEqual(store.pluginUpdateRuns["good"], .updated)
        XCTAssertEqual(store.pluginUpdateRuns["widened"], .needsApproval(["Adds a tool"]))
        XCTAssertEqual(store.pluginUpdateRuns["scanned"], .failed("The security scan blocked it"), "nothing changed, so it never reads as updated")
        guard case .failed = store.pluginUpdateRuns["broken"] else { return XCTFail("a refusal is a failure") }
        XCTAssertFalse(store.updatesRunning)
        let sent = requester.bodies.filter { $0.path == "plugins.manage update" }
        XCTAssertEqual(sent.map { $0.body["name"] as? String }, ["good", "widened", "broken", "scanned"], "one failing never stops the rest")
        XCTAssertTrue(sent.allSatisfy { $0.body["accept_capabilities"] == nil && $0.body["force"] == nil }, "nothing is accepted unasked")

        let widened = try XCTUnwrap(updates.first { $0.id == "widened" })
        await store.approvePluginUpdate(widened)
        XCTAssertEqual(store.pluginUpdateRuns["widened"], .updated)
        XCTAssertEqual(store.pluginUpdateRuns["good"], .updated, "the others keep theirs")
        XCTAssertEqual(requester.bodies.filter { $0.body["accept_capabilities"] as? Bool == true }.map { $0.body["name"] as? String }, ["widened"])
    }

    func testASwitchStopsThePluginsNotUpdatedYet() async throws {
        let requester = SkillHubRequester(responses: ["plugins.manage check": Self.pluginCheck])
        let store = store(requester)
        await store.checkPluginUpdates()
        let updates = try found(store).updates
        requester.answer = { path, _ in
            guard path == "plugins.manage update" else { return nil }
            store.configure(requester: requester, profile: "work", plugins: requester.manage)
            return ["ok": true, "unchanged": false, "restart_required": false]
        }
        await store.updatePlugins(updates)
        XCTAssertEqual(requester.paths.filter { $0 == "plugins.manage update" }.count, 1)
        XCTAssertTrue(store.pluginUpdateRuns.isEmpty)
        XCTAssertFalse(store.updatesRunning)
        XCTAssertNil(store.pluginCheck)
    }

    func testTryAgainAsksOnlyTheHalfThatFailed() async throws {
        let requester = SkillHubRequester(responses: ["plugins.manage check": Self.pluginCheck])
        requester.failures["/api/skills/hub/updates"] = DashboardTicketBridgeError.http(status: 502, detail: "Update check failed")
        requester.answer = { path, body in
            guard path == "plugins.manage update" else { return nil }
            return body?["name"] as? String == "maps"
                ? ["ok": false, "consent_required": true, "delta_lines": ["Adds a tool"]]
                : ["ok": true, "unchanged": false, "restart_required": true]
        }
        let store = store(requester)
        await store.checkForUpdates()
        await store.updatePlugins(try found(store).updates)
        XCTAssertTrue(store.updateCheckFailed)
        requester.failures = [:]
        requester.responses["/api/skills/hub/updates"] = [
            "updates": [["name": "pdf", "identifier": "skills-sh/a/pdf"]],
            "provider_errors": [["message": "The catalog didn't answer."]]
        ]
        await store.checkForUpdates(onlyUnanswered: true)
        guard case .found(let rows) = store.hubSkillUpdates else { return XCTFail("the hub is asked again") }
        XCTAssertEqual(rows.map(\.name), ["pdf"])
        XCTAssertEqual(store.pluginUpdateRuns["weather-repo"], .updated)
        XCTAssertEqual(store.pluginUpdateRuns["maps"], .needsApproval(["Adds a tool"]), "an approval still waits")
        XCTAssertEqual(requester.paths.filter { $0 == "plugins.manage check" }.count, 1)
        XCTAssertTrue(store.updateCheckFailed, "a catalog that couldn't be asked can be tried again")

        // Asked anew, with nothing on its way, both answer afresh.
        await store.checkForUpdates()
        XCTAssertEqual(requester.paths.filter { $0 == "plugins.manage check" }.count, 2)
        XCTAssertTrue(store.pluginUpdateRuns.isEmpty)
    }

    func testCheckingDuringASkillsTabUpdateFillsBothHalves() async throws {
        let requester = SkillHubRequester(responses: [
            "plugins.manage check": Self.pluginCheck,
            "/api/skills/hub/updates": ["updates": [["name": "mine", "identifier": "github/a/mine"]]],
            "/api/skills/hub/update": ["ok": true, "name": "skills-update"],
            "/api/actions/skills-update/status": ["running": false, "exit_code": 0, "lines": [String]()]
        ])
        let store = store(requester)
        let update = Task { await store.updateHubSkills() }
        while store.skillsUpdate != .running { await Task.yield() }
        await store.checkForUpdates()
        XCTAssertEqual(try found(store).updates.count, 2, "the plugins don't wait for the hub's update")
        XCTAssertNil(store.hubSkillUpdates)
        _ = await update.value
        let deadline = Date().addingTimeInterval(5)
        while store.hubSkillUpdates == nil || store.hubSkillUpdates == .checking, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard case .found(let rows) = store.hubSkillUpdates else { return XCTFail("the hub is asked once its update is over") }
        XCTAssertEqual(rows.map(\.name), ["mine"])
    }

    /// hermes-conduit#5445: the update empties the list it had, and a skill
    /// Hermes left alone still has its update.
    func testCheckingDuringASkillsTabUpdateAsksTheHubAgainWhateverItSaidBefore() async throws {
        let requester = SkillHubRequester(responses: [
            "plugins.manage check": Self.pluginCheck,
            "/api/skills/hub/updates": ["updates": [["name": "mine", "identifier": "github/a/mine"]]],
            "/api/skills/hub/update": ["ok": true, "name": "skills-update"],
            "/api/actions/skills-update/status": ["running": false, "exit_code": 0, "lines": [String]()]
        ])
        let store = store(requester)
        await store.checkHubSkillUpdates()
        let update = Task { await store.updateHubSkills() }
        while store.skillsUpdate != .running { await Task.yield() }
        await store.checkForUpdates()
        _ = await update.value
        XCTAssertNotEqual(store.hubSkillUpdates, .found([]), "never up to date before the hub has said so")
        let deadline = Date().addingTimeInterval(5)
        while store.hubSkillUpdates == .checking, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard case .found(let rows) = store.hubSkillUpdates else { return XCTFail("the hub is asked once its update is over") }
        XCTAssertEqual(rows.map(\.name), ["mine"])
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(store.hubSkillsUpdateFinished, "it says Hermes left this one as it was")
        XCTAssertEqual(requester.paths.filter { $0.hasPrefix("/api/skills/hub/updates") }.count, 2)

        // Not asked for meanwhile: the Skills tab's own update asks nothing more.
        _ = await store.updateHubSkills()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(store.hubSkillUpdates, .found([]))
        XCTAssertEqual(requester.paths.filter { $0.hasPrefix("/api/skills/hub/updates") }.count, 2)
    }

    func testTheSheetsOwnUpdateAsksTheHubOnceAfterItWhenOpenedAgainMeanwhile() async throws {
        let requester = SkillHubRequester(responses: [
            "plugins.manage check": Self.pluginCheck,
            "/api/skills/hub/updates": ["updates": [["name": "mine", "identifier": "github/a/mine"]]],
            "/api/skills/hub/update": ["ok": true, "name": "skills-update"],
            "/api/actions/skills-update/status": ["running": false, "exit_code": 0, "lines": [String]()]
        ])
        let store = store(requester)
        await store.checkForUpdates()
        let update = Task { await store.updateAllHubSkills() }
        while store.skillsUpdate != .running { await Task.yield() }
        await store.checkForUpdates()
        let finished = await update.value
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(finished)
        XCTAssertTrue(store.hubSkillsUpdateFinished, "it says Hermes left this one as it was")
        XCTAssertEqual(requester.paths.filter { $0.hasPrefix("/api/skills/hub/updates") }.count, 2)
        // That was the check asked for: a later update from the Skills tab brings none.
        _ = await store.updateHubSkills()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(requester.paths.filter { $0.hasPrefix("/api/skills/hub/updates") }.count, 2)
    }

    /// hermes-conduit#5445: with the page closed nothing points the store at
    /// the bot opened next, so the store asks whether its own is still open.
    func testUpdatesStopOnceAnotherBotIsOpenWithThePageClosed() async throws {
        let requester = SkillHubRequester(responses: [
            "plugins.manage check": Self.pluginCheck,
            "/api/skills/hub/update": ["ok": true, "name": "skills-update"]
        ])
        var open = true
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default", plugins: requester.manage, isOpen: { open })
        await store.checkPluginUpdates()
        let updates = try found(store).updates
        XCTAssertEqual(updates.count, 2)
        requester.answer = { path, _ in
            guard path == "plugins.manage update" else { return nil }
            open = false
            return ["ok": true, "unchanged": false, "restart_required": true]
        }
        await store.updatePlugins(updates)
        XCTAssertEqual(requester.bodies.filter { $0.path == "plugins.manage update" }.map { $0.body["name"] as? String }, ["weather-repo"])
        XCTAssertNil(store.pluginUpdateRuns["maps"], "one never sent has no result")
        XCTAssertFalse(store.updatesRunning)

        await store.updateAllHubSkills()
        XCTAssertFalse(requester.paths.contains { $0.hasPrefix("/api/skills/hub/update") }, "\(requester.paths)")
        XCTAssertFalse(store.updatesRunning, "a hub update that was never sent isn't on its way")
    }

    func testAPluginUpdateWaitingBehindASaveIsNotSentOnceAnotherBotIsOpen() async throws {
        let requester = SkillHubRequester(responses: ["plugins.manage check": Self.pluginCheck])
        var open = true
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default", plugins: requester.manage, isOpen: { open })
        await store.checkPluginUpdates()
        let updates = try found(store).updates
        var release: CheckedContinuation<Void, Never>?
        let save = Task { @MainActor in
            _ = try? await ProfileConfigWriteQueue.runThrowing { @MainActor in
                await withCheckedContinuation { release = $0 }
                return true
            }
        }
        while release == nil { await Task.yield() }
        let update = Task { await store.updatePlugins(updates) }
        while !store.updatesRunning { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        open = false
        release?.resume()
        await save.value
        await update.value
        XCTAssertFalse(requester.paths.contains("plugins.manage update"), "\(requester.paths)")
        XCTAssertTrue(store.pluginUpdateRuns.isEmpty)
    }

    func testAHubUpdateWaitingForTheDashboardsPageIsNotSentOnceAnotherBotIsOpen() async {
        let requester = SkillHubRequester(responses: ["/api/skills/hub/update": ["ok": true, "name": "skills-update"]])
        var open = true
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default", plugins: requester.manage, isOpen: { open })
        requester.whilePageLoads = { open = false }
        await store.updateAllHubSkills()
        XCTAssertTrue(requester.paths.isEmpty, "\(requester.paths)")
        XCTAssertNil(store.skillsUpdate)
    }

    func testASwitchPressedBeforeThePageClosedStillGoesToItsBot() async throws {
        let requester = SkillHubRequester(responses: [
            "plugins.manage check": Self.pluginCheck,
            "plugins.manage toggle": ["ok": true]
        ])
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default", plugins: requester.manage, isOpen: { false })
        await store.checkPluginUpdates()
        let plugin = try found(store).updates[0].plugin
        try? await store.setPluginEnabled(plugin, enabled: false)
        XCTAssertEqual(requester.bodies.last { $0.path == "plugins.manage toggle" }?.body["profile"] as? String, "default")
    }

    func testTheRestartWaitsForAnUpdateFromAPluginsOwnPage() async throws {
        let requester = SkillHubRequester(responses: ["plugins.manage check": Self.pluginCheck])
        let store = store(requester)
        await store.checkPluginUpdates()
        let plugin = try found(store).updates[0].plugin
        store.pluginsNeedRestart = true
        XCTAssertTrue(store.offersPluginRestart)
        var offered: Bool?
        requester.answer = { path, _ in
            guard path == "plugins.manage update" else { return nil }
            offered = store.offersPluginRestart
            return ["ok": true, "unchanged": false, "restart_required": true]
        }
        _ = try await store.updatePlugin(plugin)
        XCTAssertEqual(offered, false, "a restart would cut it off")
        XCTAssertTrue(store.offersPluginRestart)
    }

    /// hermes-conduit#5482: the card is hidden while a change is on its way,
    /// so it can't see a restart that ends meanwhile.
    func testARestartThatEndedWhileAChangeWasOnItsWayIsNotAskedForAgain() async throws {
        let requester = SkillHubRequester(responses: ["plugins.manage check": Self.pluginCheck])
        var slot = GatewayRestartSlot()
        let dashboard = UUID()
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default", plugins: requester.manage,
                        gatewayRestarted: { slot.restarted(on: dashboard) })
        await store.checkPluginUpdates()
        let updates = try found(store).updates
        requester.answer = { path, _ in
            path == "plugins.manage update" ? ["ok": true, "unchanged": false, "restart_required": true] : nil
        }
        _ = try await store.updatePlugin(updates[0].plugin)
        XCTAssertTrue(store.offersPluginRestart)

        // Restarted from elsewhere while the next one, which changes nothing, runs.
        requester.answer = { path, _ in
            guard path == "plugins.manage update" else { return nil }
            let restart = slot.start(on: dashboard)
            XCTAssertFalse(store.offersPluginRestart, "hidden")
            slot.finish(.restarted(sharedProfiles: []), restart: restart, activeDashboardID: dashboard)
            return ["ok": true, "unchanged": true]
        }
        _ = try await store.updatePlugin(updates[1].plugin)
        XCTAssertFalse(store.offersPluginRestart, "that restart applied the first one")
        XCTAssertFalse(store.pluginsNeedRestart)

        // One that lands after the restart began may have missed it.
        requester.answer = { path, _ in
            guard path == "plugins.manage update" else { return nil }
            let restart = slot.start(on: dashboard)
            slot.finish(.restarted(sharedProfiles: []), restart: restart, activeDashboardID: dashboard)
            return ["ok": true, "unchanged": false, "restart_required": true]
        }
        _ = try await store.updatePlugin(updates[1].plugin)
        XCTAssertTrue(store.offersPluginRestart)
        store.gatewayRestartEnded()
        XCTAssertTrue(store.offersPluginRestart, "a card that saw it end keeps asking for this one")

        // A restart that failed applies nothing; the next one does.
        var restart = slot.start(on: dashboard)
        slot.finish(.failed(detail: nil), restart: restart, activeDashboardID: dashboard)
        XCTAssertTrue(store.offersPluginRestart)
        restart = slot.start(on: dashboard)
        slot.finish(.restarted(sharedProfiles: []), restart: restart, activeDashboardID: dashboard)
        XCTAssertTrue(store.offersPluginRestart, "the card is still there to say so")
        slot.dismiss()
        store.gatewayRestartEnded()
        XCTAssertFalse(store.offersPluginRestart, "its outcome cleared from the screen, it still happened")
    }

    /// A restart asked for once Hermes made the change, while Conduit still
    /// writes what it keeps of it, has loaded that change.
    func testARestartAskedForAfterHermesAnsweredAppliesTheChange() async throws {
        let requester = SkillHubRequester(responses: ["plugins.manage check": Self.pluginCheck])
        var slot = GatewayRestartSlot()
        let dashboard = UUID()
        let store = CapabilitiesStore()
        let kept = KeptAnswers(kept: { _ in ["entries": [Any]()] }, keep: { _, _, read in
            let restart = slot.start(on: dashboard)
            slot.finish(.restarted(sharedProfiles: []), restart: restart, activeDashboardID: dashboard)
            return try await read()
        })
        store.configure(requester: requester, profile: "default", dashboardAnswers: kept, plugins: requester.manage,
                        gatewayRestarted: { slot.restarted(on: dashboard) })
        await store.checkPluginUpdates()
        requester.answer = { path, _ in
            path == "plugins.manage update" ? ["ok": true, "unchanged": false, "restart_required": true] : nil
        }
        _ = try await store.updatePlugin(try found(store).updates[0].plugin)
        XCTAssertFalse(store.pluginsNeedRestart)
    }

    /// The Skills tab's update fails while an earlier update's check is still
    /// out: nothing newer overtakes that check, and the failure stands.
    func testAnEarlierUpdatesCheckDoesNotCallALaterFailureFinished() async throws {
        let requester = SkillHubRequester(responses: [
            "/api/skills/hub/updates": ["updates": [["name": "mine", "identifier": "github/a/mine"]]],
            "/api/skills/hub/update": ["ok": true, "name": "skills-update"],
            "/api/actions/skills-update/status": ["running": false, "exit_code": 0, "lines": [String]()]
        ])
        let store = store(requester)
        var held: CheckedContinuation<Void, Never>?
        requester.beforeAnswering = { path in
            if path == "/api/skills/hub/updates" { await withCheckedContinuation { held = $0 } }
        }
        let first = Task { await store.updateAllHubSkills() }
        while held == nil { await Task.yield() }
        requester.responses["/api/actions/skills-update/status"] = ["running": false, "exit_code": 1, "lines": ["boom"]]
        let second = await store.updateHubSkills()
        XCTAssertFalse(second)
        held?.resume()
        _ = await first.value
        XCTAssertFalse(store.hubSkillsUpdateFinished)
        guard case .found(let rows) = store.hubSkillUpdates else { return XCTFail("its list still counts") }
        XCTAssertEqual(rows.map(\.name), ["mine"])
        guard case .failed = store.skillsUpdate else { return XCTFail("and the failure stays") }
    }

    /// hermes-conduit#5482: one for a bot that's no longer open gives up its
    /// turn at once, instead of holding the next save until the page is ready.
    func testAHubUpdateForABotNoLongerOpenDoesNotWaitForThePage() async throws {
        let requester = SkillHubRequester(responses: ["/api/skills/hub/update": ["ok": true, "name": "skills-update"]])
        var open = true
        var waited = false
        let store = CapabilitiesStore()
        store.configure(requester: requester, profile: "default", plugins: requester.manage, isOpen: { open })
        requester.whilePageLoads = { waited = true }
        var release: CheckedContinuation<Void, Never>?
        let save = Task { @MainActor in
            _ = try? await ProfileConfigWriteQueue.runThrowing { @MainActor in
                await withCheckedContinuation { release = $0 }
                return true
            }
        }
        while release == nil { await Task.yield() }
        let update = Task { await store.updateAllHubSkills() }
        while store.skillsUpdate != .running { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        open = false
        release?.resume()
        await save.value
        _ = await update.value
        XCTAssertFalse(waited, "the next save would wait with it")
        XCTAssertTrue(requester.paths.isEmpty, "\(requester.paths)")
        XCTAssertNil(store.skillsUpdate)
    }

    /// hermes-conduit#5482: an update's later check, overtaken by another
    /// update's, says nothing about how that one went.
    func testAnOvertakenCheckDoesNotCallAFailedUpdateFinished() async throws {
        let requester = SkillHubRequester(responses: [
            "plugins.manage check": Self.pluginCheck,
            "/api/skills/hub/updates": ["updates": [["name": "mine", "identifier": "github/a/mine"]]],
            "/api/skills/hub/update": ["ok": true, "name": "skills-update"],
            "/api/actions/skills-update/status": ["running": false, "exit_code": 0, "lines": [String]()]
        ])
        let store = store(requester)
        var held: CheckedContinuation<Void, Never>?
        var checks = 0
        requester.beforeAnswering = { path in
            guard path == "/api/skills/hub/updates" else { return }
            checks += 1
            if checks == 1 { await withCheckedContinuation { held = $0 } }
        }
        let update = Task { await store.updateHubSkills() }
        while store.skillsUpdate != .running { await Task.yield() }
        await store.checkForUpdates()
        let first = await update.value
        XCTAssertTrue(first)
        while held == nil { await Task.yield() }

        requester.responses["/api/actions/skills-update/status"] = ["running": false, "exit_code": 1, "lines": ["boom"]]
        let second = await store.updateAllHubSkills()
        XCTAssertFalse(second)
        XCTAssertFalse(store.hubSkillsUpdateFinished)
        held?.resume()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertFalse(store.hubSkillsUpdateFinished, "the last update failed")
        guard case .failed = store.skillsUpdate else { return XCTFail("and says so") }
    }

    func testTheRestartIsOfferedOnceNoUpdateIsOnItsWay() async throws {
        let requester = SkillHubRequester(responses: ["plugins.manage check": Self.pluginCheck])
        let store = store(requester)
        await store.checkPluginUpdates()
        let updates = try found(store).updates
        var offered: [Bool] = []
        requester.answer = { path, _ in
            guard path == "plugins.manage update" else { return nil }
            offered.append(store.offersPluginRestart)
            return ["ok": true, "unchanged": false, "restart_required": true]
        }
        await store.updatePlugins(updates)
        XCTAssertEqual(offered, [false, false], "a restart would cut off the second one")
        XCTAssertTrue(store.offersPluginRestart)
        store.pluginsNeedRestart = false
        XCTAssertFalse(store.offersPluginRestart)
    }

    func testAHubUpdateWaitingBehindASaveIsNotSentAfterASwitch() async throws {
        let requester = SkillHubRequester(responses: ["/api/skills/hub/update": ["ok": true, "name": "skills-update"]])
        let store = store(requester)
        var release: CheckedContinuation<Void, Never>?
        let save = Task { @MainActor in
            _ = try? await ProfileConfigWriteQueue.runThrowing { @MainActor in
                await withCheckedContinuation { release = $0 }
                return true
            }
        }
        while release == nil { await Task.yield() }
        let pressed = store.generation
        let update = Task { await store.updateAllHubSkills() }
        while store.skillsUpdate != .running { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        store.configure(requester: requester, profile: "work", plugins: requester.manage)
        release?.resume()
        await save.value
        _ = await update.value
        XCTAssertTrue(requester.paths.isEmpty, "\(requester.paths)")
        // Pressed for the last bot, started only after the switch.
        await store.updateAllHubSkills(generation: pressed)
        XCTAssertTrue(requester.paths.isEmpty, "\(requester.paths)")
    }

    func testARefusedPluginCheckGivesHermesReasonAndKeepsTheListOnItsWay() async throws {
        let requester = SkillHubRequester(responses: [
            "plugins.manage check": ["ok": false, "error": "Plugins are locked on this host"],
            "plugins.manage list": ["plugins": [
                ["name": "weather", "key": "weather", "source": "git", "status": "enabled", "install_dir": "/p/weather"]
            ]],
            "/api/dashboard/plugins/hub": ["plugins": [[String: Any]]()]
        ])
        let store = store(requester)
        requester.beforeAnswering = { path in
            guard path == "plugins.manage list" else { return }
            await store.checkPluginUpdates()
        }
        await store.loadPlugins(catalog: false)
        XCTAssertEqual(store.pluginCheck, .failed("Plugins are locked on this host"))
        XCTAssertEqual(store.pluginRecords?.rows.map(\.name), ["weather"])
    }

    func testUpdateAllHubSkillsListsWhatHermesLeft() async {
        let requester = SkillHubRequester(responses: [
            "/api/skills/hub/updates": ["updates": [
                ["name": "pdf", "identifier": "skills-sh/a/pdf"], ["name": "mine", "identifier": "github/a/mine"],
                ["name": "Acme", "identifier": "plugin.0f:acme", "state": "update_available"]
            ], "provider_errors": [["source": "plugin.1a", "code": "timeout", "message": "The catalog didn't answer."]]],
            "/api/skills/hub/update": ["ok": true, "name": "skills-update"],
            "/api/actions/skills-update/status": ["running": false, "exit_code": 0, "lines": ["1 skill(s) kept your local edits: mine."]]
        ])
        let store = store(requester)
        await store.checkForUpdates()
        guard case .found(let before) = store.hubSkillUpdates else { return XCTFail("the hub answered") }
        XCTAssertEqual(before.filter { !$0.needsHermesReview }.map(\.name), ["pdf", "mine"])
        XCTAssertEqual(before.filter(\.needsHermesReview).map(\.name), ["Acme"], "Hermes' run leaves a plugin's catalog out")
        XCTAssertEqual(store.hubSkillCheckProblems, ["The catalog didn't answer."])
        XCTAssertFalse(store.hubSkillsUpdateFinished)

        requester.responses["/api/skills/hub/updates"] = ["updates": [["name": "mine", "identifier": "github/a/mine"]]]
        await store.updateAllHubSkills()
        XCTAssertTrue(store.hubSkillsUpdateFinished)
        guard case .found(let left) = store.hubSkillUpdates else { return XCTFail("the hub is asked again") }
        XCTAssertEqual(left.map(\.name), ["mine"], "a run that ends well can still leave one alone")
        XCTAssertEqual(requester.paths.filter { $0 == "/api/skills/hub/update" }.count, 1)
        XCTAssertNil(requester.bodies.first { $0.path == "/api/skills/hub/update" }?.body["name"], "one run for all of them")

        requester.responses["/api/actions/skills-update/status"] = ["running": false, "exit_code": 1, "lines": ["Not updated: mine"]]
        await store.updateAllHubSkills()
        XCTAssertEqual(store.skillsUpdate, .failed("Not updated: mine"))
        XCTAssertFalse(store.hubSkillsUpdateFinished)
        XCTAssertEqual(store.hubSkillUpdates, .found(left), "it stays listed, to try again")
    }
}

private final class SkillHubRequester: DashboardJSONRequester {
    var responses: [String: [String: Any]]
    var failure: Error?
    /// Paths that fail with this error instead of answering.
    var failures: [String: Error] = [:]
    /// An answer worked out from what was sent, before `responses`.
    var answer: (@MainActor (_ path: String, _ body: [String: Any]?) throws -> [String: Any]?)?
    /// Runs before each answer: a test can do something else meanwhile.
    var beforeAnswering: (@MainActor (_ path: String) async -> Void)?
    /// Runs before a request that asks its owner last of all goes out, as a
    /// bridge waits for its page to load.
    var whilePageLoads: (@MainActor () async -> Void)?
    private(set) var paths: [String] = []
    private(set) var bodies: [(path: String, body: [String: Any])] = []

    init(responses: [String: [String: Any]]) {
        self.responses = responses
    }

    /// Hermes' plugin actions (`plugins.manage`), answered as the route
    /// `plugins.manage <action>` and recorded in `paths`.
    var manage: CapabilitiesStore.PluginManager {
        { action, profile, params in
            var params = params
            params["action"] = action
            params["profile"] = profile
            return try await self.requestJSON(path: "plugins.manage \(action)", method: "RPC", body: params, timeoutMilliseconds: 0, maxResponseBytes: 0)
        }
    }

    func requestJSON(path: String, method: String, body: [String: Any]?, timeoutMilliseconds: Int, maxResponseBytes: Int,
                     beforeSend: @escaping @MainActor @Sendable () throws -> Void) async throws -> [String: Any] {
        await whilePageLoads?()
        try beforeSend()
        return try await requestJSON(path: path, method: method, body: body, timeoutMilliseconds: timeoutMilliseconds, maxResponseBytes: maxResponseBytes)
    }

    func requestJSON(path: String, method: String, body: [String: Any]?, timeoutMilliseconds: Int, maxResponseBytes: Int) async throws -> [String: Any] {
        paths.append(path)
        if let failure { throw failure }
        let bare = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        if let body { bodies.append((bare, body)) }
        await beforeAnswering?(bare)
        if let failure = failures[bare] { throw failure }
        if let answered = try await answer?(bare, body) { return answered }
        guard let response = responses[bare] else { throw URLError(.fileDoesNotExist) }
        return response
    }
}
