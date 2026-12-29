import XCTest
@testable import Conduit

final class ModelPickerTests: XCTestCase {
    /// Hermes' approval modes (manual, smart, off), each with its own mark
    /// on the model chip; a chat's own YOLO runs it as Off, and a Hermes that
    /// reports no mode gets no mark (Eric, 2026-12-03).
    func testApprovalModesReadAsHermesReportsThemAndYoloRunsAsOff() {
        XCTAssertEqual(ApprovalMode(reported: " Smart "), .smart)
        XCTAssertEqual(ApprovalMode(reported: "manual"), .manual)
        XCTAssertEqual(ApprovalMode(reported: "off"), .off)
        XCTAssertNil(ApprovalMode(reported: nil), "an older Hermes reports none")
        XCTAssertNil(ApprovalMode(reported: "on"), "not a mode Hermes has")

        XCTAssertEqual(ApprovalMode.effective(reported: "smart", yolo: true), .off)
        XCTAssertEqual(ApprovalMode.effective(reported: nil, yolo: true), .off)
        XCTAssertEqual(ApprovalMode.effective(reported: "manual", yolo: false), .manual)
        XCTAssertNil(ApprovalMode.effective(reported: nil, yolo: false))

        XCTAssertEqual(Set(ApprovalMode.allCases.map(\.symbol)).count, 3, "each mode has its own mark")
    }

    /// A model the catalog doesn't list can be typed into the search and
    /// used as an id (issue 2841): one word only, offered on every provider
    /// that doesn't list it, the provider holding the pick first.
    func testATypedModelIDIsOfferedOnProvidersThatDontListIt() {
        XCTAssertEqual(modelSearchTypedID("  deepseek-v4-0528 "), "deepseek-v4-0528")
        XCTAssertNil(modelSearchTypedID("sonnet openrouter"))
        XCTAssertNil(modelSearchTypedID("   "))

        let openai = ProviderInfo(name: "openai", models: [ModelInfo(id: "gpt-5", label: nil, reasoningCapable: false)])
        let deepinfra = ProviderInfo(name: "deepinfra", models: [], displayName: "DeepInfra")
        let custom = ProviderInfo(name: "custom:lab", models: [ModelInfo(id: "qwen3", label: nil, reasoningCapable: false)], aliases: ["lab"])
        let providers = [openai, deepinfra, custom]

        XCTAssertEqual(modelSearchTypedIDProviders(providers, id: "gpt-5-preview", preferred: nil).map(\.name), ["openai", "deepinfra", "custom:lab"])
        XCTAssertEqual(modelSearchTypedIDProviders(providers, id: "gpt-5-preview", preferred: "lab").map(\.name), ["custom:lab", "openai", "deepinfra"])
        // A provider listing that exact id picks its own row instead.
        XCTAssertEqual(modelSearchTypedIDProviders(providers, id: "GPT-5", preferred: "openai").map(\.name), ["deepinfra", "custom:lab"])
    }

    /// A Model page's own Refresh models keeps a failure said until one
    /// lands, and leaves the setting's read alone once the dashboard or
    /// profile changed under it (#2847's reviews).
    func testAModelPageRefreshKeepsItsFailureAndSkipsAStalePage() {
        let dashboard = UUID()
        XCTAssertEqual(modelChooserRefreshLanded(loaded: false, asked: (dashboard, "default"), now: (dashboard, "default")), true)
        XCTAssertEqual(modelChooserRefreshLanded(loaded: true, asked: (dashboard, "default"), now: (dashboard, "default")), false)
        XCTAssertNil(modelChooserRefreshLanded(loaded: true, asked: (dashboard, "default"), now: (UUID(), "default")))
        XCTAssertNil(modelChooserRefreshLanded(loaded: false, asked: (dashboard, "default"), now: (dashboard, "work")))
    }

    /// A catalog fetch that failed says so, with Try Again, instead of
    /// "No models are available" or loading forever (#1016). A re-load that
    /// fails keeps the rows it already had.
    func testModelCatalogTellsAFailedFetchFromAnEmptyOne() {
        let row = ProviderInfo(name: "openai", models: [ModelInfo(id: "gpt-5", label: nil, reasoningCapable: false)])
        XCTAssertEqual(ModelCatalogState.of(providers: nil, failed: false), .loading)
        XCTAssertEqual(ModelCatalogState.of(providers: nil, failed: true), .failed)
        XCTAssertEqual(ModelCatalogState.of(providers: [], failed: false), .empty)
        XCTAssertEqual(ModelCatalogState.of(providers: [], failed: true), .failed)
        XCTAssertEqual(ModelCatalogState.of(providers: [row], failed: false), .ready)
        XCTAssertEqual(ModelCatalogState.of(providers: [row], failed: true), .ready)
    }

    /// A picker opens on the models kept from Hermes' last answer (#1533):
    /// a read that fails keeps them up and says so, Hermes' answer replaces
    /// them, and with nothing kept it loads, fails and empties as before.
    func testAPickerOpensOnTheKeptModels() {
        let kept = ProviderInfo(name: "openai", models: [ModelInfo(id: "gpt-5", label: nil, reasoningCapable: false)])
        let answer = ProviderInfo(name: "anthropic", models: [ModelInfo(id: "opus", label: nil, reasoningCapable: true)])
        var catalog = KeptModelCatalog()
        catalog.showKept([kept])
        XCTAssertEqual(catalog.state, .ready)
        XCTAssertFalse(catalog.answered, "The kept models can't be picked until Hermes answers")
        catalog.readStarted()
        catalog.readFailed()
        XCTAssertEqual(catalog.providers, [kept])
        XCTAssertTrue(catalog.keptRowsFailed, "The kept models stay, saying the read failed")
        XCTAssertFalse(catalog.answered, "A list that didn't load is never picked from")
        catalog.readStarted()
        XCTAssertFalse(catalog.keptRowsFailed, "Try Again asks again")
        catalog.hermesAnswered([answer])
        XCTAssertEqual(catalog.providers, [answer])
        XCTAssertTrue(catalog.answered)
        catalog.showKept([kept])
        XCTAssertEqual(catalog.providers, [answer], "Kept models never replace Hermes' answer")
        catalog.readStarted()
        catalog.readFailed()
        XCTAssertEqual(catalog.providers, [answer])
        XCTAssertTrue(catalog.keptRowsFailed, "A Refresh models that fails after an answer says so too (issue 1807)")
        XCTAssertTrue(catalog.answered, "Rows Hermes gave can still be picked")

        var fresh = KeptModelCatalog()
        fresh.showKept([])
        XCTAssertEqual(fresh.state, .loading, "Nothing kept")
        fresh.readFailed()
        XCTAssertEqual(fresh.state, .failed)
        XCTAssertFalse(fresh.keptRowsFailed, "The failed state says it, with no rows")
        fresh.readStarted()
        fresh.hermesAnswered([])
        XCTAssertEqual(fresh.state, .empty)
    }

    /// The kept answer leaves out a provider Hermes can't detect the
    /// credentials of, so the chat's model is folded into the rows the sheet
    /// opens on: checked from the first frame, and still there when the read
    /// fails, but never picked until Hermes answers (issue 3595).
    func testAPickerOpensOnTheKeptModelsWithTheChatsModelChecked() {
        let kept = ProviderInfo(name: "openai", models: [ModelInfo(id: "gpt-5", label: nil, reasoningCapable: false)])
        var catalog = KeptModelCatalog()

        catalog.showKept([kept], display: modelProvidersIncludingCurrentSelection(
            [kept], model: "gemini-3.8-flash", provider: "antigravity-subscription-directsdk"))

        XCTAssertEqual(catalog.state, .ready)
        XCTAssertEqual(catalog.providers.map(\.name), ["antigravity-subscription-directsdk", "openai"])
        XCTAssertEqual(catalog.listed ?? [], [kept], "The folded row is shown, not listed as Hermes'")
        XCTAssertFalse(catalog.answered, "The folded row can't be picked until Hermes answers")
        catalog.readStarted()
        catalog.readFailed()
        XCTAssertEqual(catalog.providers.map(\.name), ["antigravity-subscription-directsdk", "openai"], "A failed read keeps it")
        XCTAssertTrue(catalog.keptRowsFailed)
    }

    /// A folded row gives the Add provider sheet no catalog. With nothing
    /// kept, the chat's model shows alone from the first frame and stays
    /// after a failed read, but no catalog is listed until Hermes answers,
    /// so a new endpoint's key waits (issue 3595).
    func testAFoldedRowIsNoCatalogToReserveNamesFrom() {
        let kept = ProviderInfo(name: "openai", models: [ModelInfo(id: "gpt-5", label: nil, reasoningCapable: false)])
        let answer = ProviderInfo(name: "anthropic", models: [ModelInfo(id: "opus", label: nil, reasoningCapable: true)])
        let selection = (model: "gemini-3.8-flash", provider: "antigravity-subscription-directsdk")

        var bare = KeptModelCatalog()
        bare.showKept(
            [], display: modelProvidersIncludingCurrentSelection([], model: selection.model, provider: selection.provider))
        XCTAssertEqual(bare.state, .ready, "The chat's model shows alone, with nothing kept")
        XCTAssertEqual(bare.providers.map(\.name), ["antigravity-subscription-directsdk"])
        XCTAssertNil(bare.listed, "Nothing kept is no catalog, folded row or not")
        bare.readStarted()
        bare.readFailed()
        XCTAssertEqual(bare.providers.count, 1, "A failed read keeps the row")
        XCTAssertTrue(bare.keptRowsFailed)
        XCTAssertNil(bare.listed, "and still gives no catalog")

        var withKept = KeptModelCatalog()
        withKept.showKept(
            [kept], display: modelProvidersIncludingCurrentSelection([kept], model: selection.model, provider: selection.provider))
        XCTAssertEqual(withKept.listed ?? [], [kept], "The folded row is shown, not listed as Hermes'")
        withKept.readStarted()
        withKept.readFailed()
        XCTAssertEqual(withKept.listed ?? [], [kept], "A failed read keeps the kept catalog, the folded row aside")

        var answered = KeptModelCatalog()
        answered.hermesAnswered(
            [answer], display: modelProvidersIncludingCurrentSelection([answer], model: selection.model, provider: selection.provider))
        XCTAssertEqual(answered.listed ?? [], [answer])
        answered.hermesAnswered(
            [], display: modelProvidersIncludingCurrentSelection([], model: selection.model, provider: selection.provider))
        XCTAssertEqual(answered.listed, [ProviderInfo](), "An empty answer is still Hermes' catalog")
    }

    // MARK: - Model switch

    func testTapOnlySwitchesModelWhenTheSelectionDiffers() {
        XCTAssertFalse(modelPickerSelectionChanged(
            selectedModel: "gpt-5", selectedProvider: "openrouter",
            runtimeModel: "gpt-5", runtimeProvider: "OpenRouter"))
        XCTAssertTrue(modelPickerSelectionChanged(
            selectedModel: "claude-x", selectedProvider: "openrouter",
            runtimeModel: "gpt-5", runtimeProvider: "openrouter"))
        XCTAssertTrue(modelPickerSelectionChanged(
            selectedModel: "gpt-5", selectedProvider: "openai",
            runtimeModel: "gpt-5", runtimeProvider: "openrouter"))
    }

    func testTapDoesNotSwitchWithoutACompleteSelection() {
        XCTAssertFalse(modelPickerSelectionChanged(
            selectedModel: "", selectedProvider: "openrouter",
            runtimeModel: "gpt-5", runtimeProvider: "openrouter"))
        XCTAssertFalse(modelPickerSelectionChanged(
            selectedModel: "gpt-5", selectedProvider: "",
            runtimeModel: "", runtimeProvider: ""))
    }

    func testGuardedModelSwitchIsReportedAsNeedingConfirmation() {
        let result: AnyCodable = .object([
            "key": .string("model"),
            "value": .string("big-model"),
            "warning": .string("legacy"),
            "confirm_required": .bool(true),
            "confirm_message": .string("This session holds ~150,000 tokens of context."),
            "scope": .string("session")
        ])

        let outcome = ModelSwitchOutcome(from: result, requestedModel: "big-model")

        XCTAssertTrue(outcome.confirmRequired)
        XCTAssertEqual(outcome.confirmMessage, "This session holds ~150,000 tokens of context.")
    }

    func testAppliedModelSwitchReportsTheResolvedModel() {
        let result: AnyCodable = .object([
            "key": .string("model"),
            "value": .string("anthropic/claude-sonnet"),
            "confirm_required": .bool(false),
            "confirm_message": .string("")
        ])

        let outcome = ModelSwitchOutcome(from: result, requestedModel: "sonnet")

        XCTAssertEqual(outcome, ModelSwitchOutcome(model: "anthropic/claude-sonnet"))
    }

    func testDeferredModelSwitchKeepsThePick() {
        let result: AnyCodable = .object([
            "value": .string("next-model"),
            "confirm_required": .bool(false),
            "deferred": .bool(true)
        ])

        let outcome = ModelSwitchOutcome(from: result, requestedModel: "next-model")

        XCTAssertTrue(outcome.deferred)
        XCTAssertFalse(outcome.confirmRequired)
        XCTAssertEqual(outcome.model, "next-model")
    }

    func testOlderGatewayWithoutConfirmFieldsCountsAsApplied() {
        let outcome = ModelSwitchOutcome(from: .object([:]), requestedModel: "m")

        XCTAssertEqual(outcome, ModelSwitchOutcome(model: "m"))
    }

    func testEchoedRequestFlagsNeverBecomeTheModelName() {
        let result: AnyCodable = .object([
            "value": .string("gpt-5 --provider openrouter --session")
        ])

        let outcome = ModelSwitchOutcome(from: result, requestedModel: "gpt-5")

        XCTAssertEqual(outcome.model, "gpt-5")
    }

    func testLegacyWarningCarriesTheConfirmationMessage() {
        let result: AnyCodable = .object([
            "value": .string("big-model"),
            "warning": .string("Expensive model"),
            "confirm_required": .bool(true),
            "confirm_message": .string("")
        ])

        let outcome = ModelSwitchOutcome(from: result, requestedModel: "big-model")

        XCTAssertEqual(outcome.confirmMessage, "Expensive model")
    }

    // MARK: - Switch on tap

    /// Counts the switches sent and answers each with the next queued outcome.
    @MainActor
    private final class SwitchRecorder {
        var calls: [String] = []
        var outcomes: [ModelSwitchOutcome] = []
        var error: Error?

        func setModel(_ confirmed: Bool) async throws -> ModelSwitchOutcome {
            calls.append(confirmed ? "model(confirmed)" : "model")
            if let error { throw error }
            return outcomes.isEmpty ? ModelSwitchOutcome(model: "big-model") : outcomes.removeFirst()
        }
    }

    private struct StubError: LocalizedError {
        var errorDescription: String? { "offline" }
    }

    @MainActor
    func testTappedRowSwitchesAtOnceWithTheResolvedModel() async {
        let gateway = SwitchRecorder()
        gateway.outcomes = [ModelSwitchOutcome(model: "anthropic/claude-sonnet")]

        let result = await runModelPickerSwitch(to: "sonnet", confirmed: false, setModel: gateway.setModel)

        XCTAssertEqual(result, .switched(model: "anthropic/claude-sonnet", deferred: false))
        XCTAssertEqual(gateway.calls, ["model"])
    }

    @MainActor
    func testSwitchMidTurnSaysItIsDeferred() async {
        let gateway = SwitchRecorder()
        gateway.outcomes = [ModelSwitchOutcome(model: "next-model", deferred: true)]

        let result = await runModelPickerSwitch(to: "next-model", confirmed: false, setModel: gateway.setModel)

        XCTAssertEqual(result, .switched(model: "next-model", deferred: true))
    }

    @MainActor
    func testGuardedRowAsksBeforeSwitching() async {
        let gateway = SwitchRecorder()
        gateway.outcomes = [ModelSwitchOutcome(model: "big-model", confirmRequired: true, confirmMessage: "Expensive")]

        let result = await runModelPickerSwitch(to: "big-model", confirmed: false, setModel: gateway.setModel)

        XCTAssertEqual(result, .needsConfirmation("Expensive"))
        XCTAssertEqual(gateway.calls, ["model"])
    }

    @MainActor
    func testGuardWithoutAMessageNamesTheModel() async {
        let gateway = SwitchRecorder()
        gateway.outcomes = [ModelSwitchOutcome(model: "big-model", confirmRequired: true)]

        let result = await runModelPickerSwitch(to: "big-model", confirmed: false, setModel: gateway.setModel)

        XCTAssertEqual(result, .needsConfirmation("Hermes asks you to confirm switching to big-model."))
    }

    @MainActor
    func testConfirmedRetrySendsTheFlag() async {
        let gateway = SwitchRecorder()

        let result = await runModelPickerSwitch(to: "big-model", confirmed: true, setModel: gateway.setModel)

        XCTAssertEqual(result, .switched(model: "big-model", deferred: false))
        XCTAssertEqual(gateway.calls, ["model(confirmed)"])
    }

    @MainActor
    func testGatewayThatKeepsAskingAfterConfirmationIsReportedNotLooped() async {
        let gateway = SwitchRecorder()
        gateway.outcomes = [ModelSwitchOutcome(model: "big-model", confirmRequired: true, confirmMessage: "Still no")]

        let result = await runModelPickerSwitch(to: "big-model", confirmed: true, setModel: gateway.setModel)

        XCTAssertEqual(result, .failed("Still no"))
    }

    @MainActor
    func testFailedSwitchIsReported() async {
        let gateway = SwitchRecorder()
        gateway.error = StubError()

        let result = await runModelPickerSwitch(to: "big-model", confirmed: false, setModel: gateway.setModel)

        XCTAssertEqual(result, .failed("offline"))
    }

    func testUltrafastFallsBackToFastOnAModelWithoutIt() {
        XCTAssertEqual(modelPickerSpeedAfterSwitch(.ultrafast, ultrafastOffered: false), .fast)
        // A row that says nothing about Ultrafast counts as lacking it.
        XCTAssertEqual(modelPickerSpeedAfterSwitch(.ultrafast, ultrafastOffered: nil), .fast)
        XCTAssertNil(modelPickerSpeedAfterSwitch(.ultrafast, ultrafastOffered: true))
        XCTAssertNil(modelPickerSpeedAfterSwitch(.fast, ultrafastOffered: false))
        XCTAssertNil(modelPickerSpeedAfterSwitch(.normal, ultrafastOffered: nil))
    }

    // MARK: - Speed

    func testSpeedReadsTheRuntimeTier() {
        XCTAssertEqual(ModelSpeed(fast: false, serviceTier: ""), .normal)
        XCTAssertEqual(ModelSpeed(fast: true, serviceTier: "priority"), .fast)
        XCTAssertEqual(ModelSpeed(fast: true, serviceTier: "Ultrafast"), .ultrafast)
        // A gateway that only reports `fast`.
        XCTAssertEqual(ModelSpeed(fast: true, serviceTier: ""), .fast)
        // Ultrafast the route can't carry is not running fast.
        XCTAssertEqual(ModelSpeed(fast: false, serviceTier: "ultrafast"), .normal)
        // `/fast auto` and `/fast cold` report fast: false until they kick in.
        XCTAssertEqual(ModelSpeed(fast: false, serviceTier: "auto"), .normal)
    }

    func testSpeedSendsHermesFastWords() {
        XCTAssertEqual(ModelSpeed.allCases.map(\.rawValue), ["normal", "fast", "ultrafast"])
        XCTAssertEqual(ModelSpeed.allCases.map(\.serviceTier), ["", "priority", "ultrafast"])
    }

    func testProviderRowReadsUltrafastCapability() {
        let row = ProviderInfo(from: .object([
            "slug": .string("openai-codex"),
            "models": .array([.string("gpt-6.1-sol"), .string("gpt-6-mini")]),
            "capabilities": .object([
                "gpt-6.1-sol": .object(["fast": .bool(true), "reasoning": .bool(true), "ultrafast": .bool(true)]),
                "gpt-6-mini": .object(["fast": .bool(true), "reasoning": .bool(true)]),
            ]),
        ]))

        XCTAssertEqual(row?.offersUltrafast("gpt-6.1-sol"), true)
        XCTAssertEqual(row?.offersUltrafast("gpt-6-mini"), false)
        XCTAssertNil(row?.offersUltrafast("unknown-model"))
        XCTAssertEqual(row?.offersUltrafast(" GPT-6.1-Sol "), true)
    }

    func testProviderRowReadsTheNamesHermesSendsForItsModels() {
        let row = ProviderInfo(from: .object([
            "slug": .string("home"),
            "models": .array([.string("cloud-gpt"), .string("plain"), .string("blank")]),
            "model_displays": .object(["cloud-gpt": .string(" GPT-6.1 Sol "), "blank": .string(" ")]),
        ]))

        // The id stays what is picked and saved.
        XCTAssertEqual(row?.models.map(\.id), ["cloud-gpt", "plain", "blank"])
        XCTAssertEqual(row?.models.map(\.label), ["GPT-6.1 Sol", nil, nil])
        XCTAssertEqual(modelSearchMatches(in: [row].compactMap { $0 }, query: "sol").map(\.model.id), ["cloud-gpt"])
    }

    func testABlankLabelFallsBackToTheNameHermesSendsAndANamesKeyMatchesInAnyCase() {
        let row = ProviderInfo(from: .object([
            "slug": .string("home"),
            "models": .array([
                .object(["id": .string("cloud-gpt"), "label": .string(" ")]),
                .object(["id": .string("own"), "label": .string("Own Label")]),
                .object(["id": .string("blank"), "label": .string("")]),
                .string("Cased-Id"),
                .string("same"),
            ]),
            "model_displays": .object(["cloud-gpt": .string("GPT-6.1 Sol"), "own": .string("Sent"), " cased-id ": .string("Cased"), "same": .string("same")]),
        ]))

        XCTAssertEqual(row?.models.map(\.label), ["GPT-6.1 Sol", "Own Label", nil, "Cased", nil])
    }

    func testTwoModelsWithOneNameAreToldApartByTheirIds() {
        let models = [
            ModelInfo(id: "cloud-gpt", label: "GPT-6.1 Sol", reasoningCapable: false),
            ModelInfo(id: "cloud-gpt-fast", label: "GPT-6.1 Sol", reasoningCapable: false),
            ModelInfo(id: "other", label: "Other", reasoningCapable: false),
            ModelInfo(id: "plain", label: nil, reasoningCapable: false),
            ModelInfo(id: "named-as-plain", label: "plain", reasoningCapable: false),
        ]
        let row = ProviderInfo(name: "home", models: models)

        XCTAssertEqual(models.map { row.title(for: $0) }, ["cloud-gpt", "cloud-gpt-fast", "Other", "plain", "named-as-plain"])
        XCTAssertEqual(modelSearchMatches(in: [row], query: "sol").map(\.model.id), ["cloud-gpt", "cloud-gpt-fast"])
        let line = ModelChooserLinkRow.lines(pick: ModelChooserPick(provider: "home", model: "cloud-gpt-fast"), providers: [row], defaultTitle: "Default")
        XCTAssertEqual(line.value, "cloud-gpt-fast")
    }

    func testAModelHiddenWithEditTakesNoNameFromOneThatIsShown() throws {
        let sol = ModelInfo(id: "cloud-gpt", label: "GPT-6.1 Sol", reasoningCapable: false)
        let fast = ModelInfo(id: "cloud-gpt-fast", label: "GPT-6.1 Sol", reasoningCapable: false)
        let row = ProviderInfo(name: "home", models: [sol, fast])
        let visibility = ModelVisibility(hiddenModels: [ModelVisibility.key(provider: "home", model: fast.id)])

        // The tiles read the filtered row; the current model and a setting's row the whole one.
        let shown = try XCTUnwrap(visibility.visible([row]).first)
        XCTAssertEqual(shown.title(for: sol), "GPT-6.1 Sol")
        XCTAssertEqual(row.title(for: sol, hiding: visibility), "GPT-6.1 Sol")
        let pick = ModelChooserPick(provider: "home", model: sol.id)
        XCTAssertEqual(ModelChooserLinkRow.lines(pick: pick, providers: [row], defaultTitle: "", hiding: visibility).value, "GPT-6.1 Sol")
        let tagged = TaggedModelChoice(defaultTag: "", selection: VoiceJobModelSettingsSection.tag(provider: "home", model: sol.id))
        XCTAssertEqual(tagged.lines(in: [row], defaultTitle: "", hiding: visibility).value, "GPT-6.1 Sol")
        // The hidden one, still found by a setting's search or held as a pick, shows its id.
        XCTAssertEqual(row.title(for: fast, hiding: visibility), "cloud-gpt-fast")
        // With the whole provider hidden, two of one name are still told apart.
        XCTAssertEqual(row.title(for: sol, hiding: ModelVisibility(hiddenProviders: ["home"])), "cloud-gpt")
    }

    func testANameThatIsAHiddenModelsIdIsNotShown() throws {
        // The hidden one is still on screen as its id: the provider page's default, the current model.
        let hidden = ModelInfo(id: "Shared", label: nil, reasoningCapable: false)
        let named = ModelInfo(id: "b", label: "Shared", reasoningCapable: false)
        let row = ProviderInfo(name: "home", models: [hidden, named])
        let visibility = ModelVisibility(hiddenModels: [ModelVisibility.key(provider: "home", model: hidden.id)])

        let listed = ProviderDetailPage.listedModels(row: row, selection: ("home", hidden.id), visibility: visibility)
        XCTAssertEqual(listed.map { row.title(for: $0, hiding: visibility) }, ["Shared", "b"])
        // The tiles and lists, on the filtered row, say the same.
        let shown = try XCTUnwrap(visibility.visible([row]).first)
        XCTAssertEqual(shown.models.map { shown.title(for: $0) }, ["b"])
    }

    // MARK: - Reasoning levels

    func testReasoningLevelReadsTheRuntimeEffortWord() {
        XCTAssertEqual(ReasoningEffortLevel(runtimeEffort: ""), .off)
        XCTAssertEqual(ReasoningEffortLevel(runtimeEffort: "off"), .off)
        XCTAssertEqual(ReasoningEffortLevel(runtimeEffort: " High "), .high)
        XCTAssertEqual(ReasoningEffortLevel(runtimeEffort: "xhigh"), .xhigh)
        XCTAssertNil(ReasoningEffortLevel(runtimeEffort: "turbo"))
    }

    func testReasoningDisplayTitleReadsUnlistedWords() {
        XCTAssertEqual(ReasoningEffortLevel.displayTitle(for: "high"), ReasoningEffortLevel.high.title)
        XCTAssertEqual(ReasoningEffortLevel.displayTitle(for: ""), ReasoningEffortLevel.off.title)
        XCTAssertEqual(ReasoningEffortLevel.displayTitle(for: "extra-high"), "Extra High")
        XCTAssertEqual(ReasoningEffortLevel.displayTitle(for: "deep_think"), "Deep Think")
    }

    func testReasoningLevelsRunFromOffToUltra() {
        XCTAssertEqual(ReasoningEffortLevel.allCases.map(\.rawValue),
                       ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"])
    }

    /// A `model.options` row as Hermes 1.1 sends a llama.cpp endpoint's: one
    /// model with declared levels, one that declares none, and one whose
    /// route refuses Off.
    private static let localRow: [String: Any] = [
        "slug": "gufo", "name": "Gufo", "aliases": ["custom:gufo", "gufo"],
        "models": ["Qwen4-35B-A3B", "deepseek-local", "always-thinks"],
        "capabilities": [
            "Qwen4-35B-A3B": ["fast": false, "reasoning": true, "reasoning_efforts": ["none", "low", "medium", "max"]] as [String: Any],
            "deepseek-local": ["fast": false, "reasoning": true] as [String: Any],
            "always-thinks": ["fast": false, "reasoning": true, "can_disable_reasoning": false] as [String: Any],
        ] as [String: Any],
    ]

    func testAModelOffersOnlyTheReasoningLevelsItDeclares() throws {
        let row = try XCTUnwrap(ProviderInfo(from: AnyCodable.from(Self.localRow)))

        XCTAssertEqual(row.reasoningLevels(for: "Qwen4-35B-A3B"), [.off, .low, .medium, .max])
        XCTAssertEqual(row.reasoningLevels(for: " qwen4-35b-a3b "), [.off, .low, .medium, .max])
        XCTAssertEqual(row.reasoningLevels(for: "deepseek-local"), ReasoningEffortLevel.allCases, "none declared: the full ladder")
        XCTAssertEqual(row.reasoningLevels(for: "typed-by-hand"), ReasoningEffortLevel.allCases)
        XCTAssertEqual(row.reasoningLevels(for: "always-thinks"), ReasoningEffortLevel.allCases.filter { $0 != .off })
    }

    /// A setting with levels of its own offers the ones the model takes too,
    /// and keeps its own where that would leave none.
    func testASettingsOwnLevelsAreNarrowedToTheModels() {
        let delegate = ReasoningEffortLevel.allCases.filter { $0 != .off }
        var row = ProviderInfo(name: "gufo", models: [], reasoningCapabilities: [
            "qwen": ModelReasoningCapability(efforts: ["none", "low", "medium", "max"]),
            "gemma": ModelReasoningCapability(efforts: ["none"]),
        ])
        XCTAssertEqual(row.reasoningLevels(for: "qwen", of: delegate), [.low, .medium, .max])
        XCTAssertEqual(row.reasoningLevels(for: "gemma"), [.off])
        XCTAssertEqual(row.reasoningLevels(for: "gemma", of: delegate), delegate)
        // Only words Conduit doesn't list: the full ladder, never an Off the route refuses.
        let unknown = ProviderInfo(name: "gufo", models: [], reasoningCapabilities: [
            "thinks": ModelReasoningCapability(efforts: ["deep"]),
            "always-thinks": ModelReasoningCapability(efforts: ["deep"], canDisable: false),
        ])
        XCTAssertEqual(unknown.reasoningLevels(for: "thinks"), ReasoningEffortLevel.allCases)
        XCTAssertEqual(unknown.reasoningLevels(for: "always-thinks"), delegate)

        // Edit's hidden models and a folded row keep what the row says.
        row = ModelVisibility().visible([row])[0]
        XCTAssertEqual(row.reasoningLevels(for: "qwen"), [.off, .low, .medium, .max])
        row = modelProvidersIncludingCurrentSelection([row], model: "qwen", provider: "gufo")[0]
        XCTAssertEqual(row.reasoningLevels(for: "qwen"), [.off, .low, .medium, .max])
    }

    /// What the composer keeps: who the rows are, under every name a chat
    /// can give them, and their models that take fewer levels, not the rest.
    func testTheComposerKeepsTheRowsNamesAndTheModelsThatNarrow() {
        let rows = ProviderInfo.narrowingReasoning(in: ["providers": [
            ["slug": "openai", "models": ["gpt-6"], "capabilities": ["gpt-6": ["fast": true, "reasoning": true]]] as [String: Any],
            Self.localRow,
        ] as [[String: Any]]])

        XCTAssertEqual(rows.map(\.name), ["openai", "gufo"])
        XCTAssertEqual(rows.flatMap(\.models), [])
        XCTAssertEqual(rows.first?.reasoningCapabilities, [:])
        XCTAssertEqual(rows.last?.reasoningCapabilities.keys.sorted(), ["Qwen4-35B-A3B", "always-thinks"])
        XCTAssertEqual(rows.row(named: "custom:gufo")?.reasoningLevels(for: "Qwen4-35B-A3B"), [.off, .low, .medium, .max])
        XCTAssertEqual(ProviderInfo.narrowingReasoning(in: [:]), [])
        XCTAssertEqual(ProviderInfo.narrowingReasoning(in: ["providers": [["slug": "openai", "models": ["gpt-6"]] as [String: Any]]]), [],
                       "nothing kept where no model takes fewer")
    }

    /// A provider that names no levels keeps the full ladder, though
    /// another one it's an alias of declares some for the same model.
    func testAProviderIsNeverNarrowedByOneItsAnAliasOf() {
        let rows = ProviderInfo.narrowingReasoning(in: ["providers": [
            Self.localRow,
            ["slug": "custom:gufo", "models": ["Qwen4-35B-A3B"]] as [String: Any],
        ] as [[String: Any]]])

        XCTAssertEqual(rows.row(named: "custom:gufo")?.reasoningLevels(for: "Qwen4-35B-A3B"), ReasoningEffortLevel.allCases)
        XCTAssertEqual(rows.row(named: "gufo")?.reasoningLevels(for: "Qwen4-35B-A3B"), [.off, .low, .medium, .max])
    }

    // MARK: - Switched row

    private let sonnetRow = ModelPickerSelection(model: "sonnet", provider: "anthropic")

    @MainActor
    func testEmptyComposerOwnsItsModelUntilSuccessfulCreation() throws {
        let suite = "ModelPickerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(defaults: defaults, loadSavedConnection: false)
        let dashboard = UUID()
        state.savedDashboardRegistry.activeDashboardID = dashboard
        state.activeProfile = "work"
        state.runtime.model = "previous"
        func chip() -> String { ComposerInputs(state, chat: state).composerModel }
        XCTAssertTrue(state.stageNewChatModel("first", provider: "a"))
        let first = try XCTUnwrap(state.newChatModelDraft)
        XCTAssertEqual(chip(), "first")
        state.newSessionCreationsInFlight = 1
        XCTAssertFalse(state.stageNewChatModel("late", provider: "b"))
        state.newSessionCreationsInFlight = 0 // failed create
        XCTAssertEqual(state.newChatModelDraft, first)
        state.activeSessionId = "existing"
        XCTAssertNil(state.newChatModelDraft)
        XCTAssertFalse(state.stageNewChatModel("wrong", provider: "b"))
        XCTAssertEqual(chip(), "previous")
        state.activeSessionId = nil
        state.activeProfile = "other"
        XCTAssertNil(state.newChatModelDraft)
        state.activeProfile = "work"
        state.savedDashboardRegistry.activeDashboardID = UUID()
        state.activeProfile = "work"
        XCTAssertNil(state.newChatModelDraft)
        XCTAssertTrue(state.stageNewChatModel("second", provider: "b"))
        let second = try XCTUnwrap(state.newChatModelDraft)
        state.savedDashboardRegistry.activeDashboardID = dashboard
        state.activeProfile = "work"
        XCTAssertEqual(state.newChatModelDraft, first)
        state.consumeNewChatModel(second)
        XCTAssertTrue(state.stageNewChatModel("first", provider: "a"))
        state.consumeNewChatModel(first) // a newer identical pick isn't the same edit
        let current = try XCTUnwrap(state.newChatModelDraft)
        XCTAssertEqual(current.provider, "a")
        state.consumeNewChatModel(current)
        XCTAssertNil(state.newChatModelDraft)
        XCTAssertTrue(state.stageNewChatModel("private", provider: "c"))
        let beforeSignOut = try XCTUnwrap(state.newChatModelDraft)
        state.composerDraftStore.removeDrafts(forDashboard: dashboard)
        XCTAssertNil(state.newChatModelDraft)
        XCTAssertNil(state.currentModelDraft(id: beforeSignOut.id))
        XCTAssertTrue(state.stageNewChatModel("new-account", provider: "d"))
        XCTAssertNil(state.currentModelDraft(id: beforeSignOut.id))
        state.composerDraftStore.removeAll()
        XCTAssertNil(state.newChatModelDraft)
    }

    @MainActor
    func testOnlyTheJustCreatedChatDisplaysItsChoiceUntilRuntimeArrives() throws {
        let suite = "ModelPickerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(defaults: defaults, loadSavedConnection: false)
        let dashboard = UUID()
        state.savedDashboardRegistry.activeDashboardID = dashboard
        state.activeProfile = "work"
        func chip() -> String { ComposerInputs(state, chat: state).composerModel }
        XCTAssertTrue(state.stageNewChatModel("picked", provider: "custom"))
        let pick = try XCTUnwrap(state.newChatModelDraft)
        XCTAssertTrue(state.stageNewChatModel("next draft", provider: "other"))
        state.consumeNewChatModel(pick)
        state.activeSessionId = "created"
        state.runtime.model = ""
        state.shownChat.newChatOpenedSessionID = "created"
        XCTAssertNil(state.composerModelChoice, "A live chat with no pick cannot borrow a new draft")
        XCTAssertTrue(state.showsJustCreatedChat, "an open Model sheet takes its first runtime, a pick or not (issue 5134)")
        state.shownChat.newChatModelChoice = pick
        XCTAssertEqual(chip(), "picked")
        XCTAssertEqual(state.composerModelChoice?.provider, "custom")
        state.runtime.model = "server"
        XCTAssertNil(state.composerModelChoice)
        XCTAssertEqual(chip(), "server")
        state.runtime.model = ""
        state.activeProfile = "other"
        XCTAssertNil(state.composerModelChoice)
        state.activeProfile = "work"
        state.savedDashboardRegistry.activeDashboardID = UUID()
        state.activeProfile = "work"
        XCTAssertNil(state.composerModelChoice)
        state.savedDashboardRegistry.activeDashboardID = dashboard
        state.activeProfile = "work"
        state.shownChat.newChatOpenedSessionID = "unrelated"
        state.shownChat.newChatModelChoice = pick
        XCTAssertNil(state.composerModelChoice)
        XCTAssertFalse(state.showsJustCreatedChat)
    }

    func testRuntimeSelectionReplacesTheProvisionalRowWithoutUnlockingAnUnansweredCatalog() {
        var catalog = KeptModelCatalog()
        catalog.showKept([], display: modelProvidersIncludingCurrentSelection([], model: "picked", provider: "anthropic"))
        XCTAssertEqual(catalog.providers.first?.models.first?.id, "picked")
        catalog.readFailed()
        let route = ModelPickerSelection(model: "server", provider: "other")
        catalog.showRuntimeSelection(route)
        XCTAssertEqual(catalog.providers, modelProvidersIncludingCurrentSelection([], model: "server", provider: "other"))
        XCTAssertNil(catalog.listed)
        XCTAssertFalse(catalog.answered)
        XCTAssertTrue(catalog.failed)
    }

    func testPreSessionPickIsRecognizedAgainstAnEmptyRuntime() {
        let selection = ModelPickerSelection(model: "qwen4-test", provider: "coder")
        XCTAssertTrue(modelPickerShouldSwitch(
            selection, lastSwitched: nil, runtimeModel: "", runtimeProvider: ""))
    }

    func testAliasRowAlreadySwitchedIsNotSentAgain() {
        let last = ModelPickerSwitchedRow(selection: sonnetRow, resolvedModel: "anthropic/claude-sonnet")

        XCTAssertFalse(modelPickerShouldSwitch(
            sonnetRow, lastSwitched: last,
            runtimeModel: "anthropic/claude-sonnet", runtimeProvider: "anthropic"))
    }

    func testSwitchedRowResyncsWhenTheRuntimeMoved() {
        let last = ModelPickerSwitchedRow(selection: sonnetRow, resolvedModel: "anthropic/claude-sonnet")

        XCTAssertTrue(modelPickerShouldSwitch(
            sonnetRow, lastSwitched: last,
            runtimeModel: "gpt-5", runtimeProvider: "openrouter"))
    }

    func testAliasRowIsSentWhenNothingWasSwitchedYet() {
        XCTAssertTrue(modelPickerShouldSwitch(
            sonnetRow, lastSwitched: nil,
            runtimeModel: "anthropic/claude-sonnet", runtimeProvider: "anthropic"))
    }

    // MARK: - Search (#1388)

    private let searchCatalog = [
        ProviderInfo(
            name: "openrouter",
            models: [
                ModelInfo(id: "anthropic/claude-sonnet-4.5", label: nil, reasoningCapable: true),
                ModelInfo(id: "openai/gpt-5", label: nil, reasoningCapable: true),
            ],
            displayName: "OpenRouter"
        ),
        ProviderInfo(
            name: "anthropic",
            models: [ModelInfo(id: "claude-sonnet-4-5", label: "Claude Sonnet 4.5", reasoningCapable: true)]
        ),
    ]

    /// The same model from two providers comes back twice, each match
    /// carrying the provider that serves it.
    func testSearchKeepsEachProviderOfTheSameModel() {
        let matches = modelSearchMatches(in: searchCatalog, query: "sonnet")
        XCTAssertEqual(matches.map(\.provider.name), ["openrouter", "anthropic"])
        XCTAssertEqual(matches.map(\.model.id), ["anthropic/claude-sonnet-4.5", "claude-sonnet-4-5"])
        XCTAssertEqual(matches.map(\.provider.title), ["OpenRouter", "anthropic"])
        XCTAssertEqual(Set(matches.map(\.id)).count, 2)
    }

    /// Every word must match the model or its provider, so a provider's
    /// name narrows a model several serve down to one of them.
    func testSearchWordsCanNameTheProvider() {
        XCTAssertEqual(modelSearchMatches(in: searchCatalog, query: "Sonnet  openrouter").map(\.provider.name), ["openrouter"])
        XCTAssertEqual(modelSearchMatches(in: searchCatalog, query: "OPENROUTER").count, 2)
        // A label matches too.
        XCTAssertEqual(modelSearchMatches(in: searchCatalog, query: "sonnet 4.5").count, 2)
        XCTAssertTrue(modelSearchMatches(in: searchCatalog, query: "luna").isEmpty)
        XCTAssertTrue(modelSearchMatches(in: searchCatalog, query: "   ").isEmpty)
    }

    func testArrowKeysStayOnTheResults() {
        XCTAssertEqual(modelSearchHighlight(0, moving: 1, count: 3), 1)
        XCTAssertEqual(modelSearchHighlight(2, moving: 1, count: 3), 2)
        XCTAssertEqual(modelSearchHighlight(0, moving: -1, count: 3), 0)
        XCTAssertEqual(modelSearchHighlight(4, moving: 0, count: 0), 0)
    }

    /// Only a Mac or a hardware keyboard opens the sheet typing; a touch
    /// phone keeps its keyboard down.
    func testSearchTakesFocusOnlyWithAKeyboard() {
        XCTAssertTrue(modelSearchFocusesOnOpen(onMac: true, hardwareKeyboard: false))
        XCTAssertTrue(modelSearchFocusesOnOpen(onMac: false, hardwareKeyboard: true))
        XCTAssertFalse(modelSearchFocusesOnOpen(onMac: false, hardwareKeyboard: false))
    }

    /// A chat can run on a provider Hermes' list leaves out, whose
    /// credentials it can't detect (issue 3595). The model it runs on gets a
    /// row to check instead of none.
    func testCurrentSelectionAddsARowForAProviderHermesLeftOut() {
        let gemini = ProviderInfo(name: "gemini", models: [ModelInfo(id: "gemini-4-hydrogen", label: nil, reasoningCapable: false)])

        let merged = modelProvidersIncludingCurrentSelection(
            [gemini], model: "gemini-3.8-flash-high", provider: "antigravity-subscription-directsdk")

        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].name, "antigravity-subscription-directsdk")
        XCTAssertEqual(merged[0].models.map(\.id), ["gemini-3.8-flash-high"])
        XCTAssertEqual(merged[1], gemini)
    }

    /// An empty row, name and aliases included, is seeded with the model and
    /// keeps what Hermes said about it. A populated row missing the model
    /// stays as Hermes filtered it.
    func testCurrentSelectionSeedsAnEmptyRowAndLeavesAPopulatedOne() {
        let skeleton = ProviderInfo(
            name: "antigravity-subscription-directsdk",
            models: [],
            displayName: "Antigravity Subscription DirectSDK",
            aliases: ["antigravity-direct"],
            isCurrent: true
        )

        let seeded = modelProvidersIncludingCurrentSelection(
            [skeleton], model: "gemini-3.8-flash", provider: " Antigravity-Direct ")

        XCTAssertEqual(seeded.count, 1)
        XCTAssertEqual(seeded[0].name, "antigravity-subscription-directsdk")
        XCTAssertEqual(seeded[0].models.map(\.id), ["gemini-3.8-flash"])
        XCTAssertEqual(seeded[0].displayName, "Antigravity Subscription DirectSDK")
        XCTAssertEqual(seeded[0].aliases, ["antigravity-direct"])
        XCTAssertTrue(seeded[0].isCurrent)

        let row = ProviderInfo(name: "gemini", models: [ModelInfo(id: "gemini-4-hydrogen", label: nil, reasoningCapable: false)])
        XCTAssertEqual(
            modelProvidersIncludingCurrentSelection([row], model: "gemini-4-neon", provider: "Gemini "),
            [row])
    }

    /// Nothing runs on a bare `custom` row's endpoint as far as the picker
    /// can tell, and no selection is nothing to add.
    func testCurrentSelectionAddsNothingWithoutAUsableSelection() {
        let row = ProviderInfo(name: "custom:relay", models: [])

        XCTAssertEqual(modelProvidersIncludingCurrentSelection([row], model: "m", provider: ""), [row])
        XCTAssertEqual(modelProvidersIncludingCurrentSelection([row], model: " ", provider: "gemini"), [row])
        XCTAssertEqual(modelProvidersIncludingCurrentSelection([row], model: "m", provider: " Custom "), [row])
    }
}
