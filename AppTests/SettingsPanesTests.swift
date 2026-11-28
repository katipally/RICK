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

    func testExportAddsLessonsAndArchivedSectionsOnlyWhenTheyHoldAny() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryStore(directory: root), lessons = MemoryStore(directory: root.appendingPathComponent("lessons"))
        _ = try await store.remember("Prefers short answers", source: "keep it short")
        let old = try await store.remember("Lives in Porto", source: "I live in Porto")
        _ = try await store.archive(id: old.id, reason: .contradicted, by: "user")
        _ = try await lessons.remember("Ask which calendar before adding an event.", source: "next time ask which calendar", origin: "chat", did: "Added it to Work")
        let model = MemoryPaneModel(store: store, lessons: lessons)
        let text = await model.exportText()
        XCTAssertTrue(text.contains("\n## Lessons\n\n- Ask which calendar before adding an event.\n  Saved 20") && text.contains("\n  After Rick: Added it to Work\n"))
        XCTAssertTrue(text.contains("\n## Archived\n\n- Lives in Porto\n  Saved 20") && text.contains("\n  Archived 20") && text.contains(": No longer true\n"))
        let factsOnly = MemoryPaneModel.exported(await store.facts())
        XCTAssertFalse(factsOnly.contains("## "))
    }

    func testExportPutsTheProfileFirstSinceForgetAllDeletesIt() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryStore(directory: root)
        try await store.updateProfile("Name: Sam")
        _ = try await store.remember("Prefers short answers", source: "keep it short")
        let text = await MemoryPaneModel(store: store).exportText()
        XCTAssertTrue(text.hasPrefix("# What Rick remembers\n\n## Profile\n\n- Name: Sam\n\n## Memories\n\n- Prefers short answers\n"))
    }

    func testUndoingOneLearnedUpdateBringsBackTheFactItReplaced() async throws {
        let root = folder()
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        let memory = try XCTUnwrap(core.toolSystem.memory)
        let old = try await memory.remember("The user's dog Max is 4 years old.", source: "Max is 4", origin: "chat")
        let new = try await MemoryJournalEntry.$currentGroup.withValue("reflect-update") {
            try await memory.remember("The user's dog Max is 5 years old.", source: "Max turned 5 today", origin: "chat", replacing: old.id, writer: MemoryWriter(path: .reflect))
        }
        let model = LearnedModel(core: core)
        await model.undo(new)
        let (live, archived) = await (memory.facts().map(\.text), memory.archived().map(\.id))
        XCTAssertEqual(live, [old.text])
        XCTAssertTrue(archived.isEmpty)
        XCTAssertNil(model.error)
    }

    func testEditingAMemoryInSettingsMarksItAsTheUsersOwn() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryStore(directory: root)
        let fact = try await store.remember("The user has a cat called Pixel.", source: "my cat is Pixel", origin: "chat", writer: MemoryWriter(path: .reflect))
        XCTAssertFalse(fact.isProtected)
        let model = MemoryPaneModel(store: store)
        await model.load()
        await model.revise(fact, to: "The user has a cat called Pixel and a dog called Rex.")
        let found = await store.fact(id: fact.id)
        let saved = try XCTUnwrap(found)
        XCTAssertEqual(saved.text, "The user has a cat called Pixel and a dog called Rex.")
        XCTAssertEqual(saved.writer?.path, .settings)
        XCTAssertTrue(saved.isProtected)
        XCTAssertEqual(MemoryPaneModel.provenanceLine(saved), "Edited by you")
    }

    func testForgetAllEmptiesFactsArchiveAndLessons() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryStore(directory: root), lessons = MemoryStore(directory: root.appendingPathComponent("lessons"))
        _ = try await store.remember("Prefers short answers", source: "keep it short")
        let old = try await store.remember("Lives in Porto", source: "I live in Porto")
        _ = try await store.archive(id: old.id, reason: .stale, by: "lint")
        _ = try await lessons.remember("Ask before sending mail.", source: "ask before sending", origin: "chat")
        let model = MemoryPaneModel(store: store, lessons: lessons)
        await model.load()
        XCTAssertFalse(model.isEmpty)
        await model.forgetAll()
        XCTAssertTrue(model.facts.isEmpty && model.archived.isEmpty && model.lessonCount == 0 && model.isEmpty)
        let left = await lessons.facts()
        XCTAssertTrue(left.isEmpty)
        XCTAssertEqual(MemoryPaneModel(store: nil).isEmpty, true)
    }

    func testUndoingALearningPassRevertsEveryChangeInIt() async throws {
        let root = folder()
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        let memory = try XCTUnwrap(core.toolSystem.memory)
        let kept = try await memory.remember("The user drinks green tea.", source: "I drink green tea", origin: "chat")
        try await MemoryJournalEntry.$currentGroup.withValue("reflect-test") {
            _ = try await memory.remember("The user has a cat called Pixel.", source: "my cat is Pixel", origin: "chat", writer: MemoryWriter(path: .reflect))
            _ = try await memory.remember("The user lives in Lisbon.", source: "I live in Lisbon", origin: "chat", writer: MemoryWriter(path: .reflect))
        }
        let model = LearnedModel(core: core)
        await model.load()
        let pass = try XCTUnwrap(model.batches.first { $0.id == "reflect-test" }?.pass)
        XCTAssertEqual(pass.entries.count, 2)
        await model.undoPass("reflect-test")
        let left = await memory.facts().map(\.text)
        XCTAssertEqual(left, [kept.text])
        XCTAssertNil(model.error)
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
