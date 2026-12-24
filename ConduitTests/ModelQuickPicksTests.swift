import XCTest
@testable import Conduit

final class ModelQuickPicksTests: XCTestCase {
    private func model(_ id: String) -> ModelInfo {
        ModelInfo(id: id, label: nil, reasoningCapable: true)
    }

    private lazy var openrouter = ProviderInfo(
        name: "openrouter",
        models: [model("opus"), model("sonnet"), model("deepseek")],
        aliases: ["custom:openrouter"],
        quota: ProviderQuota(row: ["slug": "openrouter", "usage": ["windows": [["label": "Key", "used_percent": 10] as [String: Any]]]])
    )
    private lazy var zai = ProviderInfo(name: "zai", models: [model("glm"), model("opus")])

    /// Pins keep their order and their provider: the same model from two
    /// providers is two pins, and a pin made under an alias is that row's.
    func testPinsArePerProviderInPinOrder() {
        var picks = ModelQuickPicks()
        picks.togglePin(model: "glm", provider: zai)
        picks.togglePin(model: "opus", provider: openrouter)
        XCTAssertTrue(picks.isPinned(model: "opus", provider: openrouter))
        XCTAssertFalse(picks.isPinned(model: "opus", provider: zai))

        let rows = picks.pinnedRows(in: [openrouter, zai])
        XCTAssertEqual(rows.map(\.id), ["zai\u{1F}glm", "openrouter\u{1F}opus"])

        picks.togglePin(model: "opus", provider: openrouter)
        XCTAssertEqual(picks.pinnedRows(in: [openrouter, zai]).map(\.model.id), ["glm"])

        let aliased = ModelQuickPicks(pinned: [ModelQuickPick(provider: "custom:openrouter", model: "sonnet")])
        XCTAssertTrue(aliased.isPinned(model: "sonnet", provider: openrouter))
        XCTAssertEqual(aliased.pinnedRows(in: [openrouter]).map(\.provider.name), ["openrouter"])
    }

    /// A switch puts the model switched to first and the one left next, so
    /// switching back is one tap; the list stays at its limit.
    func testASwitchLeadsTheRecentModelsWithTheOneLeftNext() {
        var picks = ModelQuickPicks()
        picks.recordSwitch(
            to: ModelQuickPick(provider: "zai", model: "glm"),
            from: ModelQuickPick(provider: "openrouter", model: "opus")
        )
        XCTAssertEqual(picks.recent.map(\.model), ["glm", "opus"])

        picks.recordSwitch(
            to: ModelQuickPick(provider: "openrouter", model: "opus"),
            from: ModelQuickPick(provider: "zai", model: "glm")
        )
        XCTAssertEqual(picks.recent.map(\.model), ["opus", "glm"], "No duplicates")

        for index in 0..<20 {
            picks.recordSwitch(to: ModelQuickPick(provider: "p", model: "m\(index)"), from: nil)
        }
        XCTAssertEqual(picks.recent.count, ModelQuickPicks.recentLimit)
        XCTAssertEqual(picks.recent.first?.model, "m19")
    }

    /// Recent rows leave out the model in use (shown above them), pinned
    /// models, and models the catalog doesn't list (or hides), up to three.
    func testRecentRowsSkipTheCurrentPinnedAndUnlistedModels() {
        let picks = ModelQuickPicks(
            pinned: [ModelQuickPick(provider: "zai", model: "glm")],
            recent: [
                ModelQuickPick(provider: "openrouter", model: "opus"),
                ModelQuickPick(provider: "zai", model: "glm"),
                ModelQuickPick(provider: "gone", model: "old"),
                ModelQuickPick(provider: "openrouter", model: "sonnet"),
                ModelQuickPick(provider: "zai", model: "opus"),
                ModelQuickPick(provider: "openrouter", model: "deepseek"),
                ModelQuickPick(provider: "openrouter", model: "extra"),
            ]
        )
        let rows = picks.recentRows(
            in: [openrouter, zai],
            excluding: ModelPickerSelection(model: "opus", provider: "custom:openrouter")
        )
        XCTAssertEqual(rows.map(\.id), ["openrouter\u{1F}sonnet", "zai\u{1F}opus", "openrouter\u{1F}deepseek"])
    }

    /// Each level owns an equal column the strip's full height, and a
    /// finger past either end stays on the end level.
    func testReasoningStepsPickTheStepUnderTheFinger() {
        let width: CGFloat = 320
        XCTAssertEqual(ReasoningEffortSteps.level(atX: 0, width: width), .off)
        XCTAssertEqual(ReasoningEffortSteps.level(atX: 39.9, width: width), .off)
        XCTAssertEqual(ReasoningEffortSteps.level(atX: 40, width: width), .minimal)
        XCTAssertEqual(ReasoningEffortSteps.level(atX: 150, width: width), .medium)
        XCTAssertEqual(ReasoningEffortSteps.level(atX: 319, width: width), .ultra)
        XCTAssertEqual(ReasoningEffortSteps.level(atX: -30, width: width), .off)
        XCTAssertEqual(ReasoningEffortSteps.level(atX: 500, width: width), .ultra)
        XCTAssertEqual(ReasoningEffortSteps.level(atX: 10, width: 0), .off)
    }

    /// VoiceOver's swipes step one level and stop at the ends; a level
    /// Conduit doesn't list steps from Medium.
    func testReasoningStepsStepForVoiceOver() {
        XCTAssertEqual(ReasoningEffortSteps.level(stepping: .medium, by: 1), .high)
        XCTAssertEqual(ReasoningEffortSteps.level(stepping: .off, by: -1), .off)
        XCTAssertEqual(ReasoningEffortSteps.level(stepping: .ultra, by: 1), .ultra)
        XCTAssertEqual(ReasoningEffortSteps.level(stepping: nil, by: 1), .high)
    }

    /// A level the model doesn't take steps to the nearest one it does, on
    /// the side asked for.
    func testReasoningStepsStepFromALevelTheModelDoesntTake() {
        let levels: [ReasoningEffortLevel] = [.off, .low, .high]
        XCTAssertEqual(ReasoningEffortSteps.level(stepping: .medium, by: 1, levels: levels), .high)
        XCTAssertEqual(ReasoningEffortSteps.level(stepping: .medium, by: -1, levels: levels), .low)
        XCTAssertEqual(ReasoningEffortSteps.level(stepping: .max, by: -1, levels: levels), .high)
        XCTAssertNil(ReasoningEffortSteps.level(stepping: .max, by: 1, levels: levels), "a step up never lowers it")
        XCTAssertNil(ReasoningEffortSteps.level(stepping: .off, by: -1, levels: [.low, .high]))
        XCTAssertNil(ReasoningEffortSteps.level(stepping: nil, by: 1, levels: [.off, .low]), "nor from one Conduit doesn't list")
        XCTAssertEqual(ReasoningEffortSteps.level(stepping: nil, by: -1, levels: [.off, .low]), .low)
    }

    /// A setting whose reasoning has fewer levels (a helper's slot, no
    /// Ultra) splits the strip among those, and VoiceOver stops at its last.
    func testReasoningStepsTakeASettingsOwnLevels() {
        let levels = VoiceJobModelSettingsSection.chooserLevels
        XCTAssertFalse(levels.contains(.ultra))
        XCTAssertEqual(ReasoningEffortSteps.level(atX: 319, width: 320, levels: levels), .max)
        XCTAssertEqual(ReasoningEffortSteps.level(stepping: .max, by: 1, levels: levels), .max)
        let delegate = ReasoningEffortLevel.allCases.filter { $0 != .off }
        XCTAssertEqual(ReasoningEffortSteps.level(atX: 0, width: 320, levels: delegate), .minimal)
    }

    /// Models hidden with Edit leave the lists of every Model page, and a
    /// hidden provider takes its models with it.
    func testHiddenModelsLeaveTheLists() {
        let visibility = ModelVisibility(
            hiddenProviders: ["zai"],
            hiddenModels: [ModelVisibility.key(provider: "openrouter", model: "deepseek")]
        )
        let shown = visibility.visible([openrouter, zai])
        XCTAssertEqual(shown.map(\.name), ["openrouter"])
        XCTAssertEqual(shown.first?.models.map(\.id), ["opus", "sonnet"])
        XCTAssertEqual(shown.first?.aliases, ["custom:openrouter"], "an alias still finds the row")
        XCTAssertEqual(shown.first?.quota, openrouter.quota, "its quota line stays on the row")
        // Edit's search finds a provider by the name its card shows.
        let go = ProviderInfo(name: "opencode-go", models: [model("glm")], displayName: "OpenCode Go")
        XCTAssertTrue(ModelVisibilityEditor.namesMatch(go, "opencode go"))
        XCTAssertTrue(ModelVisibilityEditor.namesMatch(go, "opencode-go"))
        XCTAssertFalse(ModelVisibilityEditor.namesMatch(go, "kimi"))
        XCTAssertTrue(visibility.isHidden(model: "glm", provider: zai))
        XCTAssertTrue(visibility.isHidden(model: "deepseek", provider: openrouter))
        XCTAssertFalse(visibility.isHidden(model: "opus", provider: openrouter))
    
        // A provider's page in Models & providers leaves them out too, but
        // keeps the profile's default so it still shows which one runs.
        XCTAssertEqual(ProviderDetailPage.listedModels(row: openrouter, selection: nil, visibility: visibility).map(\.id), ["opus", "sonnet"])
        XCTAssertEqual(ProviderDetailPage.listedModels(row: openrouter, selection: ("openrouter", "deepseek"), visibility: visibility).map(\.id),
                       openrouter.models.map(\.id))
        XCTAssertEqual(ProviderDetailPage.listedModels(row: zai, selection: nil, visibility: visibility).map(\.id), [])
    }

    /// A setting's row names the model and the provider it runs on, as the
    /// catalog spells them; a provider pinned alone is its default model.
    func testASettingsRowNamesItsModelAndProvider() {
        let labelled = ProviderInfo(name: "openrouter", models: [ModelInfo(id: "anthropic/opus", label: "Opus", reasoningCapable: true)],
                                    displayName: "OpenRouter")
        let listed = ModelChooserLinkRow.lines(
            pick: ModelChooserPick(provider: "openrouter", model: "anthropic/opus"),
            providers: [labelled], defaultTitle: "Same as chats", reasoning: "High"
        )
        XCTAssertEqual(listed.value, "Opus")
        XCTAssertEqual(listed.detail, "OpenRouter · High")
        let held = ModelChooserLinkRow.lines(pick: ModelChooserPick(provider: "gone", model: "old"), providers: [labelled], defaultTitle: "x")
        XCTAssertEqual(held.value, "old", "a model the catalog no longer lists shows as saved")
        XCTAssertEqual(held.detail, "gone")
        let inherited = ModelChooserLinkRow.lines(pick: nil, providers: [labelled], defaultTitle: "Same as chats")
        XCTAssertEqual(inherited.value, "Same as chats")
        XCTAssertNil(inherited.detail)
        let providerOnly = ModelChooserLinkRow.lines(pick: ModelChooserPick(provider: "openrouter", model: ""), providers: [labelled], defaultTitle: "x")
        XCTAssertEqual(providerOnly.value, VoiceJobModelSettingsSection.providerDefaultTitle("OpenRouter"))
        let aliased = ProviderInfo(name: "custom", models: [model("qwen3")], displayName: "Custom", aliases: ["custom:key"])
        let exact = ProviderInfo(name: "custom:key", models: [model("qwen3")], displayName: "Key")
        XCTAssertEqual([aliased, exact].row(named: "custom:key")?.name, "custom:key", "the row named exactly wins over an alias")
        XCTAssertEqual([aliased, exact].row(named: " Custom:Key ")?.name, "custom:key", "in any case, as aliases match")
        let keyOnly = ModelChooserLinkRow.lines(pick: ModelChooserPick(provider: "custom:key", model: ""), providers: [aliased, exact], defaultTitle: "x")
        XCTAssertEqual(keyOnly.value, VoiceJobModelSettingsSection.providerDefaultTitle("Key"))
        let keyModel = ModelChooserLinkRow.lines(pick: ModelChooserPick(provider: "custom:key", model: "qwen3"), providers: [aliased, exact], defaultTitle: "x")
        XCTAssertEqual(keyModel.detail, "Key", "a model pick names the row named exactly too")
    }
}
