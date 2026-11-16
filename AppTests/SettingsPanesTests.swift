@testable import Rick
import Foundation
import RChat
import RHome
import RModels
import RStore
import RTools
import XCTest

@MainActor
final class SettingsPanesTests: XCTestCase {
    private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("rick-panes-\(UUID().uuidString)") }

    func testMemoryListsForgetsAndUndoesAndHandlesNone() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryStore(directory: root)
        let model = MemoryPaneModel(store: store)
        await model.load()
        XCTAssertTrue(model.loaded && model.facts.isEmpty)
        let fact = try await store.remember("The user prefers short answers.", source: "keep it short")
        await model.load()
        XCTAssertEqual(model.facts.map(\.text), ["The user prefers short answers."])
        await model.forget(fact)
        XCTAssertTrue(model.facts.isEmpty && model.undoable?.text == fact.text)
        await model.undo()
        XCTAssertEqual(model.facts.map(\.text), [fact.text])
        XCTAssertNil(model.undoable)
    }

    func testExportListsEveryMemoryWithItsSourceUnderItsItem() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryStore(directory: root)
        _ = try await store.remember("Prefers short answers", source: "keep it short")
        _ = try await store.remember("Works with Alex Chen", source: "I work with Alex Chen")
        let text = MemoryPaneModel.exported(await store.facts())
        XCTAssertTrue(text.hasPrefix("# What Rick remembers\n\n- "))
        XCTAssertTrue(text.contains("- Prefers short answers\n  Saved 20") && text.contains(". You said: keep it short\n"))
        XCTAssertTrue(text.contains("- Works with Alex Chen\n  Saved 20") && text.contains(". You said: I work with Alex Chen\n"))
        XCTAssertEqual(MemoryPaneModel.exported([]), "# What Rick remembers\n\nNothing yet.\n")
    }

    func testMemoryWithoutAStoreIsEmptyAndANeverLoadedPaneIsNotLoaded() async {
        let model = MemoryPaneModel(store: nil)
        XCTAssertFalse(model.loaded)
        await model.load()
        XCTAssertTrue(model.loaded && model.facts.isEmpty)
    }

    func testAHugeMemoryListShowsAPageAndSaysHowManyAreHidden() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryStore(directory: root)
        for number in 0..<130 { _ = try await store.remember("Fact number \(number) about cats", source: "number \(number)") }
        let facts = await store.facts()
        let all = MemoryPaneModel.visible(facts, matching: "")
        XCTAssertEqual(all.shown.count, MemoryPaneModel.rowLimit)
        XCTAssertEqual(all.hidden, 30)
        let some = MemoryPaneModel.visible(facts, matching: "  NUMBER 24 ")
        XCTAssertEqual(some.shown.count, 1)
        XCTAssertEqual(some.hidden, 0)
        XCTAssertEqual(MemoryPaneModel.visible(facts, matching: "zebra").shown.count, 0)
    }

    func testBrowserConsentDefaultsToTheFirstBrowserAndChangesPerBrowser() async throws {
        let root = folder()
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        let installed = ["Google Chrome", "Brave Browser"]
        XCTAssertEqual(core.consentedBrowsers(installed: installed), ["Google Chrome"])
        XCTAssertEqual(core.consentedBrowsers(installed: []), [])
        try await core.setBrowserConsent("Brave Browser", granted: true, installed: installed)
        XCTAssertEqual(core.consentedBrowsers(installed: installed), ["Google Chrome", "Brave Browser"])
        try await core.setBrowserConsent("Google Chrome", granted: false, installed: installed)
        XCTAssertEqual(core.consentedBrowsers(installed: installed), ["Brave Browser"])
        try await core.setBrowserConsent("Brave Browser", granted: false, installed: installed)
        XCTAssertEqual(core.consentedBrowsers(installed: installed), [])
    }

    func testAHugeModelListIsNeverCappedAndSearchMatchesIdsAndFriendlyNames() {
        let models = (0..<1_400).map { ListedModel(id: "vendor/model-\($0)") } + [ListedModel(id: "Qwen3-Coder"), ListedModel(id: "claude-sonnet-5-5")]
        XCTAssertEqual(CloudModelPicker.matching(models, "").count, 1_402)
        XCTAssertEqual(CloudModelPicker.matching(models, " qwen3 ").map(\.id), ["Qwen3-Coder"])
        XCTAssertEqual(CloudModelPicker.matching(models, "model-1399").count, 1)
        XCTAssertEqual(CloudModelPicker.matching(models, "sonnet 5.5").map(\.id), ["claude-sonnet-5-5"])
        XCTAssertTrue(CloudModelPicker.matching([], "x").isEmpty)
    }

    func testRecommendedModelsLeadAndTheCurrentChoiceIsListedEvenWhenTheProviderDoesNotListIt() {
        let first = CloudProvider.anthropic.models[0]
        let listed = [ListedModel(id: "zzz"), ListedModel(id: first), ListedModel(id: "zzz")]
        let found = CloudModelPicker.sections(.anthropic, listed: listed, current: "my-own", matching: "")
        XCTAssertEqual(found.recommended.map(\.id), [first])
        XCTAssertEqual(found.others.map(\.id), ["my-own", "zzz"])
        XCTAssertEqual(CloudModelPicker.sections(.anthropic, listed: [], current: "", matching: "").others.count, 0)
        XCTAssertEqual(CloudModelPicker.sections(.anthropic, listed: listed, current: "my-own", matching: "zz").others.map(\.id), ["zzz"])
    }

    func testACustomServerIsConfiguredByAnAddressAloneAndOthersByAKey() async throws {
        let root = folder()
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        XCTAssertFalse(core.isConfigured(.custom))
        XCTAssertFalse(core.isConfigured(.openai))
        try core.setBaseURL("  http://localhost:11434/v1 ", for: .custom)
        XCTAssertEqual(core.baseURL(for: .custom), "http://localhost:11434/v1")
        XCTAssertTrue(core.isConfigured(.custom))
        try core.setBaseURL("localhost:11434", for: .custom)
        XCTAssertFalse(core.isConfigured(.custom))
        try core.setBaseURL("", for: .custom)
        XCTAssertEqual(core.baseURL(for: .custom), "")
        let listed = await core.listedModels(.custom)
        XCTAssertTrue(listed.isEmpty)
    }

    func testConsentGrantedAfterTheCoreExistsRoutesTheNextTurnToTheProviderWithoutRelaunch() async throws {
        let root = folder()
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        try core.setBaseURL("http://localhost:11434/v1", for: .custom)
        try core.setCloudModel("llama3", for: .custom)
        try core.setModelChain([ChainEntry(route: .cloud(.custom))])
        let local = DeferredBackend(contextSize: 8_192) { LocalBackend.apple }
        let request = ModelRequest(system: "", messages: [.user("hi")])
        let agents = core.subAgents(local: local, localSeesImages: false, choice: nil) { .init(request) }
        XCTAssertFalse(core.startsOnDevice(request, local: local, localSeesImages: false), "This Mac is not in the chain, so nothing runs on it unasked")
        let before = await agents.remote()
        XCTAssertTrue(String(describing: before as Any).contains("waiting for your OK"), "a sub-agent refuses until the person agrees")
        try core.setConsent(.custom, granted: true)
        let after = await agents.remote()
        XCTAssertNotNil(after)
        XCTAssertFalse(String(describing: after as Any).contains("RefusingModel"))
        try core.setConsent(.custom, granted: false)
        let revoked = await agents.remote()
        XCTAssertTrue(String(describing: revoked as Any).contains("waiting for your OK"))
    }

    func testChangingTheServerHostRevokesConsentAndForgetsItsModelButANearEditDoesNot() async throws {
        let root = folder()
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        try core.setBaseURL("http://localhost:11434/v1", for: .custom)
        try core.setConsent(.custom, granted: true)
        try core.setCloudModel("llama3", for: .custom)
        try core.setBaseURL("http://LOCALHOST:11434/v1/", for: .custom)
        XCTAssertTrue(core.hasConsent(.custom))
        XCTAssertEqual(core.cloudModel(for: .custom), "llama3")
        try core.setBaseURL("http://localhost:1234/v1", for: .custom)
        XCTAssertFalse(core.hasConsent(.custom))
        XCTAssertEqual(core.cloudModel(for: .custom), "")
        try core.setConsent(.custom, granted: true)
        try core.setCloudModel("qwen", for: .custom)
        try core.setBaseURL("https://localhost:1234/v1", for: .custom)
        XCTAssertFalse(core.hasConsent(.custom))
        XCTAssertEqual(core.cloudModel(for: .custom), "")
    }

    func testAKeyOfOnlyWhitespaceIsNotSaved() throws {
        let root = folder()
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        XCTAssertThrowsError(try core.connect(.openai, key: " \n\t "))
        XCTAssertFalse(core.keyedProviders.contains(.openai))
    }

    func testReturnInTheModelSearchCommitsOnlyAnExactIdOrTheSoleMatch() {
        let models = [ListedModel(id: "gpt-5"), ListedModel(id: "gpt-5-mini"), ListedModel(id: "claude-x")]
        XCTAssertNil(CloudModelPicker.submitted(models, typed: "gpt"))
        XCTAssertEqual(CloudModelPicker.submitted(models, typed: " gpt-5 ")?.id, "gpt-5")
        XCTAssertEqual(CloudModelPicker.submitted(models, typed: "CLAUDE")?.id, "claude-x")
        XCTAssertNil(CloudModelPicker.submitted(models, typed: "zebra"))
        XCTAssertNil(CloudModelPicker.submitted(models, typed: ""))
    }

    func testSourcesReadTheFirstChainLineAndAutoShowsAsAnyConnectedProvider() {
        XCTAssertEqual(ModelsPane.Source.pickable.map(\.title), ["This Mac", "Apple Cloud", "Your key"])
        XCTAssertEqual(ModelsPane.Source(nil), .thisMac)
        XCTAssertEqual(ModelsPane.Source(ChainEntry(route: .auto)), .anyProvider)
        XCTAssertEqual(ModelsPane.Source.anyProvider.title, "Any connected provider")
        XCTAssertEqual(ModelsPane.Source(ChainEntry(route: .local)), .thisMac)
        XCTAssertEqual(ModelsPane.Source(ChainEntry(route: .pcc)), .appleCloud)
        XCTAssertEqual(ModelsPane.Source(ChainEntry(route: .cloud(.openai), model: "gpt-5.6-sol")), .yourKey)
        XCTAssertEqual(ModelsPane.route(.anyProvider, provider: .openai), .auto)
        XCTAssertEqual(ModelsPane.route(.thisMac, provider: .openai), .local)
        XCTAssertEqual(ModelsPane.route(.appleCloud, provider: .openai), .pcc)
        XCTAssertEqual(ModelsPane.route(.yourKey, provider: .openai), .cloud(.openai))
        XCTAssertEqual(CloudProvider.allCases.map { ModelsPane.title($0) }, ["Anthropic", "Google Gemini", "OpenAI", "MiniMax", "OpenRouter", "Custom server"])
    }

    func testYourKeyShowsTheRoutedProviderThenTheLastChosenThenTheFirstConnected() {
        XCTAssertEqual(ModelsPane.keyProvider(route: .cloud(.google), remembered: .openai, connected: [.minimax]), .openai)
        XCTAssertEqual(ModelsPane.keyProvider(route: .cloud(.google), remembered: nil, connected: [.minimax]), .google)
        XCTAssertEqual(ModelsPane.keyProvider(route: .local, remembered: .openai, connected: [.minimax]), .openai)
        XCTAssertEqual(ModelsPane.keyProvider(route: .pcc, remembered: nil, connected: [.minimax, .custom]), .minimax)
        XCTAssertEqual(ModelsPane.keyProvider(route: .local, remembered: nil, connected: []), .anthropic)
    }

    func testAPickRoutesOnlyOnceItCanAnswer() {
        func route(_ source: ModelsPane.Source, connected: Bool = false, privateCloud: Bool = false) -> RoutePreference? {
            ModelsPane.usableRoute(source, provider: .openai, connected: connected, privateCloud: privateCloud)
        }
        XCTAssertEqual(route(.thisMac), .local)
        XCTAssertNil(route(.yourKey))
        XCTAssertEqual(route(.yourKey, connected: true), .cloud(.openai))
        XCTAssertNil(route(.appleCloud))
        XCTAssertEqual(route(.appleCloud, privateCloud: true), .pcc)
    }

    private func chain(_ lines: String...) -> [ChainEntry] { lines.compactMap(ChainEntry.init(setting:)) }

    func testDisconnectingOrWithdrawingAProviderLeavesTheChainWithoutItAndAFirstLineBecomesThisMac() {
        XCTAssertEqual(ModelsPane.chain(without: .cloud(.openai), from: chain("openai", "google")), chain("local", "google"))
        XCTAssertEqual(ModelsPane.chain(without: .cloud(.openai), from: chain("google", "openai:gpt-5.6-sol", "openai")), chain("google"))
        XCTAssertEqual(ModelsPane.chain(without: .cloud(.openai), from: chain("openai", "local")), chain("local"))
        XCTAssertEqual(ModelsPane.chain(without: .pcc, from: chain("pcc")), chain("local"))
        XCTAssertEqual(ModelsPane.chain(without: .pcc, from: chain("auto", "pcc")), chain("auto"))
        XCTAssertEqual(ModelsPane.chain(primary: ChainEntry(route: .pcc), in: chain("local", "google")), chain("pcc", "google"))
    }

    func testPickingTheFirstLineKeepsTheFallbacksWithoutARepeat() {
        XCTAssertEqual(ModelsPane.chain(primary: ChainEntry(route: .cloud(.google)), in: chain("local", "google", "pcc")), chain("google", "pcc"))
        XCTAssertEqual(ModelsPane.chain(primary: ChainEntry(route: .local), in: []), chain("local"))
    }

    func testFallbackLinesMoveRemoveAndAddWithoutTouchingTheFirstLineOrRepeating() {
        let base = chain("openai", "google", "local", "pcc")
        XCTAssertEqual(ModelsPane.moved(base, at: 3, by: -1), chain("openai", "google", "pcc", "local"))
        XCTAssertEqual(ModelsPane.moved(base, at: 2, by: 1), chain("openai", "google", "pcc", "local"))
        XCTAssertEqual(ModelsPane.moved(base, at: 1, by: -1), base, "the first line stays first")
        XCTAssertEqual(ModelsPane.moved(base, at: 0, by: 1), base)
        XCTAssertEqual(ModelsPane.moved(base, at: 3, by: 1), base)
        XCTAssertEqual(ModelsPane.moved(base, at: 9, by: -1), base)
        XCTAssertEqual(ModelsPane.removed(base, at: 2), chain("openai", "google", "pcc"))
        XCTAssertEqual(ModelsPane.removed(base, at: 0), base)
        XCTAssertEqual(ModelsPane.removed(base, at: 9), base)
        XCTAssertEqual(ModelsPane.added(ChainEntry(route: .auto), to: base), chain("openai", "google", "local", "pcc", "auto"))
        XCTAssertEqual(ModelsPane.added(ChainEntry(route: .local), to: base), base)
        XCTAssertEqual(ModelsPane.deduped(chain("local", "google", "local", "google:x", "google")), chain("local", "google", "google:x"))
        XCTAssertEqual(ModelsPane.moved([], at: 0, by: 1), [])
    }

    func testAddOffersWhatIsConnectedAllowedAndNotAlreadyListed() {
        XCTAssertEqual(ModelsPane.additions(connected: [], privateCloud: false, to: chain("local")).map(\.setting), ["auto"])
        XCTAssertEqual(ModelsPane.additions(connected: [.openai, .google], privateCloud: true, to: chain("openai")).map(\.setting), ["google", "local", "pcc", "auto"])
        XCTAssertEqual(ModelsPane.additions(connected: [.openai], privateCloud: false, to: chain("openai", "local", "auto")), [])
    }

    func testAModelIsStoredOnAFallbackLineOnlyWhenItDiffersFromTheProvidersPick() {
        XCTAssertNil(ModelsPane.override("gpt-5.6-terra", default: "gpt-5.6-terra"))
        XCTAssertNil(ModelsPane.override("", default: "gpt-5.6-terra"))
        XCTAssertEqual(ModelsPane.override("gpt-5.6-sol", default: "gpt-5.6-terra"), "gpt-5.6-sol")
    }

    func testErasingTheKeysLeavesNoKeyedProviderBehindWithoutARestart() async throws {
        let root = folder()
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        try core.connect(.openai, key: "sk-test-\(UUID().uuidString)")
        try core.connect(.anthropic, key: "sk-test-\(UUID().uuidString)")
        XCTAssertEqual(core.keyedProviders, [.openai, .anthropic])
        try await core.forgetAllKeys()
        XCTAssertTrue(core.keyedProviders.isEmpty)
        await core.refreshKeyedProviders()
        XCTAssertTrue(core.keyedProviders.isEmpty, "the Keychain agrees with the set")
    }

    func testConnectingNeedsAKeyAndAgreementTogetherAndDisconnectingRemovesBoth() throws {
        let root = folder()
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        XCTAssertThrowsError(try core.connect(.openai, key: "  "))
        XCTAssertFalse(core.isConnected(.openai))
        try core.connect(.openai, key: "sk-test-\(UUID().uuidString)")
        defer { try? core.disconnect(.openai) }
        XCTAssertTrue(core.isConnected(.openai) && core.keyedProviders.contains(.openai) && core.hasConsent(.openai))
        try core.disconnect(.openai)
        XCTAssertFalse(core.isConnected(.openai) || core.keyedProviders.contains(.openai) || core.hasConsent(.openai))
        try core.setBaseURL("http://localhost:11434/v1", for: .custom)
        try core.connect(.custom, key: "")
        XCTAssertTrue(core.isConnected(.custom))
        try core.disconnect(.custom)
        XCTAssertFalse(core.isConnected(.custom))
    }

    func testThinkingShowsDefaultWhenTheStoredLevelIsNoLongerOffered() {
        XCTAssertEqual(ModelsPane.shown(.high, levels: [.default, .off]), .default)
        XCTAssertEqual(ModelsPane.shown(.off, levels: [.default, .off]), .off)
        XCTAssertEqual(ModelsPane.title(.medium), "Medium")
        XCTAssertEqual(ModelsPane.title(.default), "Fast")
    }

    func testFastIsNotListedAgainAsTheLevelItStandsFor() {
        XCTAssertEqual(ModelsPane.choices([.default, .off, .low, .medium, .high]), [.default, .low, .medium, .high], "Fast is off here")
        XCTAssertEqual(ModelsPane.choices([.default, .low, .medium, .high]), [.default, .medium, .high], "Fast is low here")
        XCTAssertEqual(ModelsPane.choices([.default, .high]), [.default, .high], "Fast sends nothing here, so it stands for no listed level")
        XCTAssertEqual(ModelsPane.choices([.low, .high]), [.low, .high], "without Fast nothing is hidden")
        XCTAssertTrue(ModelsPane.choices([]).isEmpty)
    }

    func testImageOutputNamesWhatIsMissingAndAppleNeedsNothing() {
        XCTAssertNil(ModelsPane.imageOutputNote("apple", connected: false))
        XCTAssertNil(ModelsPane.imageOutputNote("off", connected: false))
        XCTAssertEqual(ModelsPane.imageOutputNote("openai", connected: false), "Connect OpenAI to draw with it.")
        XCTAssertEqual(ModelsPane.imageOutputNote("google", connected: false), "Connect Google Gemini to draw with it.")
        XCTAssertNil(ModelsPane.imageOutputNote("openrouter", connected: true))
        XCTAssertEqual(ModelsPane.imageOutputs.map { ModelsPane.title(output: $0) }, ["Off", "OpenAI", "Google Gemini", "OpenRouter", "Apple Image Playground"])
    }

    func testImageModelChoicesKeepTheSavedModelOnceAndHandleAnEmptyList() {
        XCTAssertEqual(ModelsPane.imageModelChoices(["a", "b"], current: "b"), ["a", "b"])
        XCTAssertEqual(ModelsPane.imageModelChoices(["a"], current: "gone"), ["gone", "a"])
        XCTAssertEqual(ModelsPane.imageModelChoices([], current: ""), [])
    }

    func testHelpersOfferSameThisMacAppleCloudWhenAllowedAndConnectedProvidersAndKeepAStoredChoice() {
        XCTAssertEqual(ModelsPane.helperTargets(connected: [], privateCloud: false, current: "same"), ["same", "local"])
        XCTAssertEqual(ModelsPane.helperTargets(connected: [.openai, .google], privateCloud: true, current: "google"), ["same", "local", "pcc", "openai", "google"])
        XCTAssertEqual(ModelsPane.helperTargets(connected: [], privateCloud: false, current: "anthropic"), ["same", "local", "anthropic"])
        XCTAssertEqual(["same", "local", "pcc", "anthropic", "auto"].map { ModelsPane.title(helper: $0) }, ["Same as chat", "This Mac", "Apple Cloud", "Anthropic", "Any connected provider"])
        XCTAssertEqual(ModelsPane.helperTarget(.cloud(.openai, model: "gpt-5.6-terra")), "openai")
        XCTAssertEqual(ModelsPane.helperChoice(target: "openai", model: "gpt-5.6-terra"), .cloud(.openai, model: "gpt-5.6-terra"))
        XCTAssertEqual(ModelsPane.helperChoice(target: "local", model: ""), .local)
    }

    func testHelperNotesSayWhenAJobFollowsTheChat() {
        XCTAssertTrue(ModelsPane.helperNotes(.same, usable: false, readsImages: false).isEmpty)
        XCTAssertEqual(ModelsPane.helperNotes(.local, usable: true, readsImages: false), ["Screen reading, desktop tasks and their checks need a model that reads images, so they follow the chat."])
        XCTAssertTrue(ModelsPane.helperNotes(.cloud(.openai, model: "gpt-5.6-terra"), usable: true, readsImages: true).isEmpty)
        XCTAssertEqual(ModelsPane.helperNotes(.cloud(.openai, model: "gpt-5.6-terra"), usable: false, readsImages: true), ["OpenAI is not available, so side jobs follow the chat."])
    }

    func testEachSideJobSlotIsStoredOnItsOwnAndStartsAsSameAsChat() throws {
        let root = folder()
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        XCTAssertEqual(AuxSlot.allCases.map(core.auxChoice), [.same, .same, .same])
        try core.setAux(.fast, .cloud(.anthropic, model: "claude-haiku-5-5"))
        XCTAssertEqual(core.auxChoice(.fast), .cloud(.anthropic, model: "claude-haiku-5-5"))
        XCTAssertEqual(core.settingsFile.value.auxModels["fast"], "anthropic:claude-haiku-5-5")
        XCTAssertTrue(core.helperReadsImages())
        try core.setAux(.vision, .local)
        try core.setAux(.voice, .pcc)
        XCTAssertEqual(core.settingsFile.value.auxModels, ["fast": "anthropic:claude-haiku-5-5", "vision": "local", "voice": "pcc"])
        try core.setAux(.vision, .same)
        XCTAssertNil(core.settingsFile.value.auxModels["vision"])
        try core.setAux(.fast, .local)
        XCTAssertFalse(core.helperReadsImages())
    }
}

/// XCTest hosts the real app, so its launch must start nothing that reads the person's Keychain, files, socket, network or permissions.
@MainActor
final class StartupGateTests: XCTestCase {
    func testTheHostedAppStartsNoServices() async throws {
        XCTAssertTrue(TestRun.isActive)
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(AppDelegate.startedServices)
    }

    func testOnlySourceAndMeetingSettingsReachTheirServices() {
        let base = RickSettings()
        var other = base
        other.voiceEnabled.toggle()
        XCTAssertEqual(ServiceSettings(base), ServiceSettings(other))
        var sources = base
        sources.sources.graph.toggle()
        XCTAssertNotEqual(ServiceSettings(base).sources, ServiceSettings(sources).sources)
        XCTAssertEqual(ServiceSettings(base).meetings, ServiceSettings(sources).meetings)
        var meetings = base
        meetings.meetingsEnabled.toggle()
        XCTAssertNotEqual(ServiceSettings(base).meetings, ServiceSettings(meetings).meetings)
        XCTAssertEqual(ServiceSettings(base).sources, ServiceSettings(meetings).sources)
    }
}
