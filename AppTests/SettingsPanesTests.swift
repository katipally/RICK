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

    /// A Rick with its own folder, whose memory and lessons stores the Memory pane reads.
    private func memoryCore(_ root: URL) throws -> RickCore {
        let home = RickHome(root: root)
        try home.prepare()
        return RickCore(database: try RickDatabase.inMemory(), home: home)
    }

    func testMemoryListsForgetsAndUndoesAndHandlesNone() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try memoryCore(root)
        let store = try XCTUnwrap(core.toolSystem.memory)
        let model = MemoryModel(core: core)
        XCTAssertFalse(model.loaded)
        await model.load()
        XCTAssertTrue(model.loaded && model.facts.isEmpty && model.changes.isEmpty && model.isEmpty)
        let fact = try await store.remember("The user prefers short answers.", source: "keep it short")
        await model.load()
        XCTAssertEqual(model.facts.map(\.text), [fact.text])
        XCTAssertEqual(model.mind.facts.map(\.id), [fact.id], "a fact the person said is always in mind")
        await model.forget(fact, reason: "")
        await model.load()
        XCTAssertTrue(model.facts.isEmpty)
        let forgot = try XCTUnwrap(model.changes.first)
        XCTAssertEqual(forgot.undo, .fact(fact.id))
        XCTAssertTrue(forgot.title.contains(fact.text))
        await model.undo(forgot)
        await model.load()
        XCTAssertEqual(model.facts.map(\.text), [fact.text])
        XCTAssertNil(model.error)
    }

    func testOnlyAFactsNewestChangeOffersUndo() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try memoryCore(root)
        let store = try XCTUnwrap(core.toolSystem.memory)
        let fact = try await store.remember("The user lives in Lisbon.", source: "I live in Lisbon")
        _ = try await store.pin(id: fact.id, true)
        let model = MemoryModel(core: core)
        await model.load()
        XCTAssertEqual(model.changes.count, 2)
        XCTAssertEqual(model.changes[0].undo, .fact(fact.id), "the pin is the newest change")
        XCTAssertTrue(model.changes[0].title.hasPrefix("Pinned"))
        XCTAssertNil(model.changes[1].undo, "the save it followed is not undone on its own")
        await model.undo(model.changes[0])
        await model.load()
        XCTAssertFalse(model.facts[0].pinned)
        XCTAssertTrue(model.changes.allSatisfy { $0.undo == nil }, "an undone change offers no second undo")
    }

    func testExportListsEveryMemoryWithItsSourceUnderItsItem() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryStore(directory: root)
        _ = try await store.remember("Prefers short answers", source: "keep it short")
        _ = try await store.remember("Works with Alex Chen", source: "I work with Alex Chen")
        let text = MemoryModel.exported(await store.facts())
        XCTAssertTrue(text.hasPrefix("# What Rick remembers\n\n- "))
        XCTAssertTrue(text.contains("- Prefers short answers\n  Saved 20") && text.contains(". You said: keep it short\n"))
        XCTAssertTrue(text.contains("- Works with Alex Chen\n  Saved 20") && text.contains(". You said: I work with Alex Chen\n"))
        XCTAssertEqual(MemoryModel.exported([]), "# What Rick remembers\n\nNothing yet.\n")
    }

    func testExportAddsLessonsAndLetGoSectionsOnlyWhenTheyHoldAny() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try memoryCore(root)
        let store = try XCTUnwrap(core.toolSystem.memory)
        _ = try await store.remember("Prefers short answers", source: "keep it short")
        let old = try await store.remember("Lives in Porto", source: "I live in Porto")
        _ = try await store.archive(id: old.id, reason: .contradicted, by: "user")
        _ = try await core.lessons.remember("Ask which calendar before adding an event.", source: "next time ask which calendar", origin: "chat", did: "Added it to Work")
        let text = await MemoryModel(core: core).exportText()
        XCTAssertTrue(text.contains("\n## Lessons\n\n- Ask which calendar before adding an event.\n  Saved 20") && text.contains("\n  After Rick: Added it to Work\n"))
        XCTAssertTrue(text.contains("\n## Let go\n\n- Lives in Porto\n  Saved 20") && text.contains("\n  Let go 20") && text.contains(": No longer true\n"))
        let facts = await store.facts()
        XCTAssertFalse(MemoryModel.exported(facts).contains("## "))
    }

    func testExportPutsAboutYouFirstSinceForgetAllDeletesIt() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryStore(directory: root)
        try await store.updateProfile("Name: Sam")
        _ = try await store.remember("Prefers short answers", source: "keep it short")
        let text = MemoryModel.exported(await store.facts(), profile: await store.profileLines())
        XCTAssertTrue(text.hasPrefix("# What Rick remembers\n\n## About you\n\n- Name: Sam\n\n## Memories\n\n- Prefers short answers\n"))
    }

    func testUndoingALearnedUpdateBringsBackTheFactItReplaced() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try memoryCore(root)
        let memory = try XCTUnwrap(core.toolSystem.memory)
        let old = try await memory.remember("The user's dog Max is 4 years old.", source: "Max is 4", origin: "chat")
        _ = try await MemoryJournalEntry.$currentGroup.withValue("reflect-update") {
            try await memory.remember("The user's dog Max is 5 years old.", source: "Max turned 5 today", origin: "chat", replacing: old.id, writer: MemoryWriter(path: .reflect))
        }
        let model = MemoryModel(core: core)
        await model.load()
        let pass = try XCTUnwrap(model.changes.first { $0.undo == .pass("reflect-update") })
        await model.undo(pass)
        let (live, gone) = await (memory.facts().map(\.text), memory.archived().map(\.id))
        XCTAssertEqual(live, [old.text])
        XCTAssertTrue(gone.isEmpty)
        XCTAssertNil(model.error)
    }

    func testEditingAMemoryInTheMemoryPaneMarksItAsTheUsersOwn() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try memoryCore(root)
        let store = try XCTUnwrap(core.toolSystem.memory)
        let fact = try await store.remember("The user has a cat called Pixel.", source: "my cat is Pixel", origin: "chat", writer: MemoryWriter(path: .reflect))
        XCTAssertFalse(fact.isProtected)
        await MemoryModel(core: core).revise(fact, to: "The user has a cat called Pixel and a dog called Rex.")
        let found = await store.fact(id: fact.id)
        let saved = try XCTUnwrap(found)
        XCTAssertEqual(saved.text, "The user has a cat called Pixel and a dog called Rex.")
        XCTAssertEqual(saved.writer?.path, .settings)
        XCTAssertTrue(saved.isProtected)
        XCTAssertEqual(saved.provenance, .you)
    }

    func testAboutYouSavesProfileLinesAndInstructionsAndRemovesALineLeftOut() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try memoryCore(root)
        let store = try XCTUnwrap(core.toolSystem.memory)
        try await store.updateProfile("Name: Sam")
        try await store.updateProfile("City: Porto")
        let model = MemoryModel(core: core)
        await model.saveAboutYou(profile: "Name: Sam\n\nCall me: Sammy\n", instructions: "Keep replies short.")
        let lines = await store.profileLines()
        XCTAssertEqual(lines, ["Name: Sam", "Call me: Sammy"])
        XCTAssertEqual(core.customInstructions, "Keep replies short.")
        await model.load()
        XCTAssertEqual(model.aboutYouUsed, model.mind.aboutYou.count + "Keep replies short.".count)
        await model.saveAboutYou(profile: "no label here", instructions: "Keep replies short.")
        XCTAssertNotNil(model.error, "a line without a label is refused with the reason")
        let kept = await store.profileLines()
        XCTAssertEqual(kept, ["Name: Sam", "Call me: Sammy"], "and nothing is written")
    }

    func testForgetAllEmptiesFactsLetGoAndLessons() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try memoryCore(root)
        let store = try XCTUnwrap(core.toolSystem.memory)
        _ = try await store.remember("Prefers short answers", source: "keep it short")
        let old = try await store.remember("Lives in Porto", source: "I live in Porto")
        _ = try await store.archive(id: old.id, reason: .stale, by: "lint")
        _ = try await core.lessons.remember("Ask before sending mail.", source: "ask before sending", origin: "chat")
        let model = MemoryModel(core: core)
        await model.load()
        XCTAssertFalse(model.isEmpty)
        await model.forgetAll()
        await model.load()
        XCTAssertTrue(model.facts.isEmpty && model.letGo.isEmpty && model.lessons.isEmpty && model.isEmpty)
    }

    func testUndoingALearningPassRevertsEveryChangeInIt() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try memoryCore(root)
        let memory = try XCTUnwrap(core.toolSystem.memory)
        let kept = try await memory.remember("The user drinks green tea.", source: "I drink green tea", origin: "chat")
        try await MemoryJournalEntry.$currentGroup.withValue("reflect-test") {
            _ = try await memory.remember("The user has a cat called Pixel.", source: "my cat is Pixel", origin: "chat", writer: MemoryWriter(path: .reflect))
            _ = try await memory.remember("The user lives in Lisbon.", source: "I live in Lisbon", origin: "chat", writer: MemoryWriter(path: .reflect))
        }
        let model = MemoryModel(core: core)
        await model.load()
        let pass = try XCTUnwrap(model.changes.first { $0.id == "reflect-test" })
        XCTAssertTrue(pass.title.hasPrefix("2 changes at"))
        await model.undo(pass)
        let left = await memory.facts().map(\.text)
        XCTAssertEqual(left, [kept.text])
        XCTAssertNil(model.error)
    }

    func testAHugeMemoryListFiltersByTextOrQuoteAndKeepsEveryMatch() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryStore(directory: root)
        for number in 0..<130 { _ = try await store.remember("Fact number \(number) about cats", source: "number \(number)") }
        let facts = await store.facts()
        XCTAssertEqual(MemoryModel.matching(facts, "").count, 130)
        XCTAssertEqual(MemoryModel.matching(facts, "  NUMBER 24 ").count, 1)
        XCTAssertEqual(MemoryModel.matching(facts, "zebra").count, 0)
        XCTAssertTrue(MemoryModel.matching([], "cats").isEmpty)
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

    func testPickingAModelFromTheSettingsPaneSelectsOnlyThatAndBlocksItWhenItsProviderLosesConsent() async throws {
        let root = folder()
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        try core.setBaseURL("http://localhost:11434/v1", for: .custom)
        try core.setConsent(.custom, granted: true)
        try core.setModel(.cloud(.custom, id: "llama3"))
        XCTAssertNil(core.modelBlocker)
        try core.setConsent(.custom, granted: false)
        XCTAssertEqual(core.selectedModel, .cloud(.custom, id: "llama3"), "withdrawing consent never moves the selection to another model")
        XCTAssertEqual(core.modelBlocker?.kind, .notReady)
    }

    func testChangingTheServerHostRevokesConsentAndClearsItsModelButANearEditDoesNot() async throws {
        let root = folder()
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        try core.setBaseURL("http://localhost:11434/v1", for: .custom)
        try core.setConsent(.custom, granted: true)
        try core.setModel(.cloud(.custom, id: "llama3"))
        try core.setBaseURL("http://LOCALHOST:11434/v1/", for: .custom)
        XCTAssertTrue(core.hasConsent(.custom))
        XCTAssertEqual(core.selectedModel, .cloud(.custom, id: "llama3"))
        try core.setBaseURL("http://localhost:1234/v1", for: .custom)
        XCTAssertFalse(core.hasConsent(.custom))
        XCTAssertNil(core.selectedModel)
    }

    func testTheSourceShowsWhatIsSelectedAndNothingWhileNothingIs() {
        XCTAssertEqual(ModelsPane.Source.allCases.map(\.title), ["This Mac", "Apple Cloud", "Your key"])
        XCTAssertNil(ModelsPane.Source(nil))
        XCTAssertEqual(ModelsPane.Source(.apple), .thisMac)
        XCTAssertEqual(ModelsPane.Source(.pcc), .appleCloud)
        XCTAssertEqual(ModelsPane.Source(.cloud(.openai, id: "gpt-5.6-sol")), .yourKey)
        XCTAssertEqual(CloudProvider.allCases.map { ModelsPane.title($0) }, ["Anthropic", "Google Gemini", "OpenAI", "MiniMax", "OpenRouter", "Custom server"])
    }

    func testYourKeyShowsTheLastChosenThenTheSelectedThenTheFirstConnected() {
        XCTAssertEqual(ModelsPane.keyProvider(selected: .cloud(.google, id: "g"), remembered: .openai, connected: [.minimax]), .openai)
        XCTAssertEqual(ModelsPane.keyProvider(selected: .cloud(.google, id: "g"), remembered: nil, connected: [.minimax]), .google)
        XCTAssertEqual(ModelsPane.keyProvider(selected: .apple, remembered: nil, connected: [.minimax, .custom]), .minimax)
        XCTAssertEqual(ModelsPane.keyProvider(selected: nil, remembered: nil, connected: []), .anthropic)
    }

    func testTheLimitsLineNamesWhatTheSelectedModelCannotDo() {
        XCTAssertEqual(ModelsPane.limits(nil), "")
        XCTAssertTrue(ModelsPane.limits(ModelCapabilities(window: 4_096, vision: false)).contains("chat only"))
        XCTAssertTrue(ModelsPane.limits(ModelCapabilities(window: 200_000, vision: true)).contains("calls tools"))
        XCTAssertTrue(ModelsPane.limits(ModelCapabilities(window: 200_000, vision: false)).contains("text only"))
        XCTAssertTrue(ModelsPane.limits(ModelCapabilities(window: 0, vision: false)).contains("Window unknown"))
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

}

/// XCTest hosts the real app, so its launch must start nothing that reads the person's Keychain, files, socket, network or permissions.
@MainActor
final class StartupGateTests: XCTestCase {
    func testTheHostedAppStartsNoServices() async throws {
        XCTAssertTrue(TestRun.isActive)
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(AppDelegate.startedServices)
    }

    func testOnlySourceSettingsReachTheSourcesService() {
        let base = RickSettings()
        var other = base
        other.voiceEnabled.toggle()
        XCTAssertEqual(ServiceSettings(base), ServiceSettings(other))
        var sources = base
        sources.sources.graph.toggle()
        XCTAssertNotEqual(ServiceSettings(base), ServiceSettings(sources))
    }
}
