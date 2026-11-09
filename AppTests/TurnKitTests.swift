import RComputer
@testable import Rick
import CryptoKit
import Foundation
import FoundationModels
import RChat
import REngine
import RHome
import RMCP
import RModels
import RStore
import RTools
import XCTest

private struct NoTasks: TaskDelegating {
    var running: Set<TaskID> { [] }
    func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary { BackgroundSummary(id: "t", title: "", status: .running) }
    func list() async -> [BackgroundSummary] { [] }
    func summary(_ id: TaskID) async -> BackgroundSummary? { nil }
    func steer(_ id: TaskID, _ text: String) async throws {}
    func stop(_ id: TaskID) async throws {}
}

@MainActor
final class TurnKitTests: XCTestCase {
    private func makeCore() throws -> (RickCore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-kit-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        core.screenHint = { "" }
        return (core, root)
    }

    private func kit(_ core: RickCore, window: Int) async -> TurnKit {
        let local = DeferredBackend(contextSize: window) { LocalBackend.apple }
        return await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("hi")], turnContext: "", userWords: "hi",
                                  taskID: nil, stop: {})
    }

    func testChatSearchNeedsTheStoreAndBothToolsWaitBehindAFourKWindow() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        var large = Set(await kit(core, window: 200_000).tools.map(\.name))
        XCTAssertTrue(large.contains("brief") && !large.contains("chat_search"), "no conversation store, no chat_search")
        core.chatSearch = SessionManager(database: try RickDatabase.inMemory())
        large = Set(await kit(core, window: 200_000).tools.map(\.name))
        XCTAssertTrue(large.contains("brief") && large.contains("chat_search"))
        let small = await kit(core, window: 4_096)
        XCTAssertTrue(Set(small.tools.map(\.name)).isDisjoint(with: ["brief", "chat_search"]), "deferred on a small window")
        XCTAssertTrue(small.request.system.contains("chat_search") && small.request.system.contains("brief"), "named in the list find_tools opens")
    }

    func testChatSearchGoesOnlyToInteractiveTurnsNeverTasksRoutinesOrOutsideCallers() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        core.chatSearch = SessionManager(database: try RickDatabase.inMemory())
        let local = DeferredBackend(contextSize: 200_000) { LocalBackend.apple }
        for source in TurnSource.allCases where source != .mcp {
            let kit = await core.turnKit(source: source, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("hi")], turnContext: "", userWords: "hi", taskID: nil, stop: {})
            XCTAssertEqual(kit.tools.map(\.name).contains("chat_search"), [.notch, .voice, .cli].contains(source), "\(source)")
        }
        let external = await core.externalTools(taskID: nil, caller: "test").map(\.name)
        XCTAssertFalse(external.contains("chat_search"))
    }

    func testASmallWindowDefersToolsToFindToolsAndALargeOneSendsThemAll() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let small = await kit(core, window: 2_048), large = await kit(core, window: 200_000)
        let smallNames = Set(small.tools.map(\.name)), largeNames = Set(large.tools.map(\.name))
        XCTAssertTrue(smallNames.contains("find_tools") && smallNames.contains("use_tool"))
        XCTAssertTrue(small.request.system.contains("More tools, not listed here"))
        XCTAssertTrue(largeNames.contains("find_tools") && !largeNames.contains("use_tool"))
        XCTAssertFalse(large.request.system.contains("More tools, not listed here"))
        XCTAssertLessThan(smallNames.count, largeNames.count)
    }

    func testGenerateImageIsOfferedOnlyWhenImageOutputIsOnAgreedToAndKeyed() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        func offered(window: Int = 200_000) async -> Bool { await kit(core, window: window).tools.map(\.name).contains("generate_image") }
        var present = await offered()
        XCTAssertFalse(present, "off by default")
        try core.setImageOutput("openai")
        present = await offered()
        XCTAssertFalse(present, "a cloud provider without the person's OK is not offered")
        try core.setConsent(.openai, granted: true)
        // The Keychain is the real one, so a key the person already saved is never overwritten.
        let hadKey = core.keyedProviders.contains(.openai)
        if !hadKey {
            present = await offered()
            XCTAssertFalse(present, "agreed to but with no saved key is not offered")
            try core.connect(.openai, key: "sk-test-\(UUID().uuidString)")
        }
        defer { if !hadKey { try? core.disconnect(.openai) } }
        present = await offered()
        XCTAssertTrue(present)
        let small = await kit(core, window: 2_048)
        XCTAssertFalse(small.tools.map(\.name).contains("generate_image"))
        XCTAssertTrue(small.request.system.contains("generate_image"), "deferred, but find_tools can be asked for it")
        try core.setImageOutput("apple")
        try core.setConsent(.openai, granted: false)
        present = await offered()
        XCTAssertEqual(present, ImageProvider.apple.isOffered(consent: ConsentLedger(), keyed: []), "Apple's needs no OK or key, only Image Playground on this Mac")
        try core.setImageOutput("off")
        present = await offered()
        XCTAssertFalse(present)
    }

    func testTheCommandLineAndTheNotchGetTheSameToolsAndPromptForTheSameInput() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        core.delegate = NoTasks()
        let local = DeferredBackend(contextSize: 200_000) { LocalBackend.apple }
        func kit(_ source: TurnSource, _ words: String = "hi", taskID: TaskID? = nil, intentWords: String? = nil) async -> TurnKit {
            await core.turnKit(source: source, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user(words)], turnContext: "Now: noon.", userWords: words, intentWords: intentWords, taskID: taskID, stop: {})
        }
        for words in ["hi", "what is on my calendar tomorrow", "click the save button"] {
            let notch = await kit(.notch, words), voice = await kit(.voice, words), cli = await kit(.cli, words)
            XCTAssertEqual(cli.tools.map(\.name), notch.tools.map(\.name), words)
            XCTAssertEqual(voice.tools.map(\.name), notch.tools.map(\.name), words)
            XCTAssertEqual(cli.request.system, notch.request.system, words)
            XCTAssertEqual(cli.request.turnContext, notch.request.turnContext, words)
            XCTAssertEqual(voice.request.system, notch.request.system, words)
            XCTAssertTrue(voice.request.turnContext.contains(SystemPrompt.voice) && !notch.request.turnContext.contains(SystemPrompt.voice), words)
            XCTAssertTrue(cli.tools.map(\.name).contains("task"), "the command line can hand work off like the Notch")
        }
    }

    func testOnlyTheDifferencesASourceRequiresChangeTheTools() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        core.delegate = NoTasks()
        let local = DeferredBackend(contextSize: 200_000) { LocalBackend.apple }
        func names(_ source: TurnSource) async -> Set<String> {
            Set(await core.turnKit(source: source, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("hi")], turnContext: "", userWords: "hi", taskID: "t_1", stop: {}).tools.map(\.name))
        }
        let notch = await names(.notch), task = await names(.task), routine = await names(.routine)
        XCTAssertEqual(task, notch.subtracting(["task"]).union(["ask_user"]), "a background task asks the person but cannot start more tasks")
        XCTAssertEqual(routine, notch.subtracting(["task", "board"]), "a routine has no one to ask, no one to report to and no screen to mark")
    }

    func testARoutinesStoredPromptPicksItsIntentEvenThoughItIsNotTheUsersWords() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = DeferredBackend(contextSize: 8_192) { LocalBackend.apple }
        func kit(intentWords: String?) async -> TurnKit {
            await core.turnKit(source: .routine, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("Run the routine.")], turnContext: "", userWords: "", intentWords: intentWords, taskID: "t_r", stop: {})
        }
        let bare = await kit(intentWords: nil), described = await kit(intentWords: "click the save button in Notes")
        XCTAssertNil(bare.request.budget)
        XCTAssertNil(described.request.budget, "the standard budget is already sized for desktop work, so the routine's own words only add the desktop guidance")
        XCTAssertTrue(described.request.turnContext.contains(String(DesktopWorkflows.guidance.prefix(80))))
        XCTAssertFalse(bare.request.turnContext.contains(String(DesktopWorkflows.guidance.prefix(80))))
    }

    func testACommandLineChatIsAConversationTheNotchListsAndContinues() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = SessionManager(database: core.database)
        let chat = ChatStore(core: core, sessions: sessions)
        let terminal = TurnRunner(store: core.taskStore, waits: nil, sessions: sessions) { _ in throw ChatError.unavailable("no model in this test") }
        let opened = try await terminal.open(.new, content: [.text("what is in Downloads")], source: .cli)
        let result = await terminal.run(TurnJob(taskID: nil, source: .cli, prompt: "what is in Downloads", userWords: "what is in Downloads"), in: opened.segmentID, recorder: nil) { _ in }
        XCTAssertNotNil(result.failure)
        let listed = try await sessions.segments().items
        XCTAssertEqual(listed.map(\.id), [opened.segmentID])
        XCTAssertEqual(listed.first?.source, "cli")
        XCTAssertEqual(listed.first?.messageCount, 2, "the message and its reply, stored where the Notch's own chats are")
        chat.continueConversation(segmentID: opened.segmentID)
        await chat.finishPendingResponse()
        XCTAssertEqual(chat.activeSegmentID, opened.segmentID)
        XCTAssertEqual(chat.messages.first?.text, "what is in Downloads")
    }

    func testTheExternalToolListIsTheTurnsOwnWithoutWhatNeedsAScreenAChatOrAModel() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        await core.refreshSkills()
        let external = Set(await core.externalTools(taskID: nil, caller: "test").map(\.name))
        let turn = Set(await kit(core, window: 200_000).tools.map(\.name))
        XCTAssertEqual(external, turn.subtracting(TurnSource.hiddenFromExternal), "one tool kit, whatever asks")
        XCTAssertTrue(Set(["files", "web", "calendar", "reminders", "contacts", "shell", "clipboard", "notify", "apps", "shortcuts", "mail", "messages", "read_skill"]).isSubset(of: external))
        XCTAssertTrue(external.isDisjoint(with: ["computer", "screen_context", "desktop_worker", "window_dom", "task", "ask_user", "wait_until", "card", "update_plan", "board", "find_tools", "use_tool"]))
        for skill in core.skillCatalog { try await core.setSkillEnabled(skill.name, false) }
        let withoutSkills = Set(await core.externalTools(taskID: nil, caller: "test").map(\.name))
        XCTAssertFalse(withoutSkills.contains("read_skill"), "a skill that is off is not readable from outside either")
    }

    func testAFallbackWindowGetsItsOwnToolsPromptAndResultBudget() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = DeferredBackend(contextSize: 2_048) { LocalBackend.apple }
        let kit = await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), windows: [200_000, 2_048], messages: [.user("hi")], turnContext: "", userWords: "hi",
                                     taskID: nil, stop: {})
        let cloud = kit.fits.fit(window: 200_000), small = kit.fits.fit(window: 2_048)
        XCTAssertEqual(kit.tools.map(\.name), cloud.tools.map(\.name))
        XCTAssertEqual(kit.request.system, cloud.system)
        XCTAssertFalse(cloud.tools.map(\.name).contains("use_tool"))
        XCTAssertTrue(small.tools.map(\.name).contains("use_tool") && small.system.contains("More tools, not listed here"))
        XCTAssertLessThan(small.tools.count, cloud.tools.count)
        XCTAssertTrue(cloud.tools.map(\.name).contains("card"))
        XCTAssertFalse(small.tools.map(\.name).contains("card"))
        XCTAssertTrue(small.system.contains("card"), "a deferred card tool is still named so find_tools can be asked for it")
        XCTAssertEqual(kit.fits.adapt(window: 2_048, request: kit.request).system, small.system)
        XCTAssertEqual(kit.fits.fit(window: 8_192).system, small.system, "a window between two built ones takes the smaller")
        func listing(_ fit: TurnFit) async throws -> Int {
            let tool = try XCTUnwrap(fit.tools.first { $0.name == "find_tools" } as? FindToolsTool)
            return try await tool.call(arguments: FindToolsArguments(GeneratedContent(json: #"{"query":"","offset":0}"#))).count
        }
        let large = try await listing(cloud), tight = try await listing(small)
        XCTAssertGreaterThan(large, tight)
        XCTAssertLessThan(tight, 1_500)
    }

    func testWaitUntilIsSizedLikeAnyToolAndOnlyOfferedToATaskThatCanWait() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        func kit(window: Int, taskID: TaskID?) async -> TurnKit {
            let local = DeferredBackend(contextSize: window) { LocalBackend.apple }
            return await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("hi")], turnContext: "", userWords: "hi", taskID: taskID, waits: core.waitStore, stop: {})
        }
        let large = await kit(window: 200_000, taskID: "t_wait"), small = await kit(window: 2_048, taskID: "t_wait"), none = await kit(window: 200_000, taskID: nil)
        XCTAssertTrue(large.tools.map(\.name).contains("wait_until"))
        XCTAssertFalse(small.tools.map(\.name).contains("wait_until"), "a small window defers it")
        XCTAssertTrue(small.request.system.contains("wait_until"), "and still names it for find_tools")
        XCTAssertFalse(none.tools.map(\.name).contains("wait_until"), "a turn with no task has nothing to park")
    }

    func testComputerToolsWaitBehindFindToolsUnlessTheTurnIsAboutTheDesktop() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        func kit(_ words: String, messages: [NeutralMessage]? = nil) async -> TurnKit {
            let local = DeferredBackend(contextSize: 8_192) { LocalBackend.apple }
            return await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: messages ?? [.user(words)], turnContext: "", userWords: words, taskID: nil, stop: {})
        }
        let plain = await kit("what is on my calendar"), desktop = await kit("click the save button")
        XCTAssertFalse(plain.tools.map(\.name).contains("computer"))
        XCTAssertTrue(plain.request.system.contains("computer (see and control Mac apps)") && plain.tools.map(\.name).contains("use_tool"), "still offered, so find_tools can be asked for it")
        XCTAssertFalse(plain.request.system.contains("screen_context"), "a screen tool named in the prompt invites a call on turns about something else")
        XCTAssertTrue(desktop.tools.map(\.name).contains("computer"))
        let earlier = NeutralMessage(role: .assistant, content: [.tool(ToolStep(id: "1", name: "computer", argument: "apps", status: .done, result: "ok"))])
        let followUp = await kit("yes do that", messages: [.user("click the Notes window"), earlier, .user("yes do that")])
        XCTAssertTrue(followUp.tools.map(\.name).contains("computer"), "a turn that continues desktop work keeps the tools")
        let later = await kit("what is on my calendar", messages: [.user("click the Notes window"), earlier, .user("ok"), .assistant("done"), .user("what is on my calendar")])
        XCTAssertTrue(later.tools.map(\.name).contains("computer"), "one desktop message adds the tools for the rest of the conversation, so the list changes at most once")
    }

    func testALargeWindowListsComputerOnEveryTurnThatIsNotSmallTalk() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        func tools(_ words: String, window: Int) async -> [String] {
            let local = DeferredBackend(contextSize: window) { LocalBackend.apple }
            return await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user(words)], turnContext: "", userWords: words, taskID: nil, stop: {}).tools.map(\.name)
        }
        let task = await tools("what is on my calendar", window: 16_384)
        XCTAssertTrue(task.contains("computer") && task.contains("screen_context"), "listed directly")
        let chat = await tools("hey", window: 16_384)
        XCTAssertFalse(chat.contains("screen_context") || chat.contains("computer"), "small talk keeps the desktop tools out")
        let small = await tools("what is on my calendar", window: 8_192)
        XCTAssertFalse(small.contains("computer"), "the 8K window keeps it behind find_tools, where it is named")
        let chatSystem = await core.turnKit(source: .notch, local: DeferredBackend(contextSize: 8_192) { LocalBackend.apple }, localSeesImages: false, model: ModelArgument("local"), messages: [.user("hey")], turnContext: "", userWords: "hey", taskID: nil, stop: {}).request.system
        XCTAssertFalse(chatSystem.contains("computer (see and control Mac apps)"), "small talk does not name the computer tool")
    }

    private func turn(_ words: String, window: Int = 8_192) async throws -> (kit: TurnKit, root: URL) {
        let (core, root) = try makeCore()
        await core.refreshSkills()
        let local = DeferredBackend(contextSize: window) { LocalBackend.apple }
        let kit = await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user(words)], turnContext: "Now: noon.\nApp used before Rick, bundleID (JSON): \"com.apple.dt.Xcode\"",
                                     userWords: words, taskID: nil, stop: {})
        return (kit, root)
    }

    /// Packages/RickKit/Tests/RModelsTests/BehaviorTests.swift builds the same turns for real models and holds these strings too.
    func testTurnKitMatchesTheBehaviorSuiteMirror() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        await core.refreshSkills()
        let hint = "App used before Rick, bundleID (JSON): \"com.apple.dt.Xcode\"\nThis is only the app's identity, not a screen observation or permission to act."
        let scenarios: [(words: String, window: Int, expected: String)] = [
            ("hey", 4_096, "files,web,find_tools,use_tool c3d1d3e26cf8"),
            ("what's on my calendar tomorrow", 4_096, "files,web,find_tools,use_tool 7afbf41a7067"),
            ("what's on my screen?", 16_384, "update_plan,files,web,calendar,reminders,memory,shell,apps,browse,contacts,computer,screen_context,desktop_worker,board,find_tools,use_tool 67dcfc32f4f0"),
            ("what's on my calendar tomorrow", 8_192, "files,web,calendar,reminders,find_tools,use_tool bfe2a1c6d7a0"),
            ("open Safari", 8_192, "files,web,calendar,reminders,find_tools,use_tool 3e11b5a2fd0f"),
            ("what's on my calendar tomorrow", 16_384, "update_plan,files,web,calendar,reminders,memory,shell,apps,browse,contacts,computer,screen_context,desktop_worker,board,find_tools,use_tool 30ff1aa52c07"),
            ("hey", 16_384, "update_plan,files,web,calendar,reminders,memory,shell,apps,browse,contacts,find_tools,use_tool 4fb563e1ef88")
        ]
        for scenario in scenarios {
            let local = DeferredBackend(contextSize: scenario.window) { LocalBackend.apple }
            let context = "Now: Mon 2026-11-02 10:05 America/Los_Angeles." + (TurnIntent.classify(scenario.words) == .desktop ? "\n" + hint : "")
            let kit = await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user(scenario.words)], turnContext: context, userWords: scenario.words,
                                         taskID: nil, stop: {})
            // What the probes find on this Mac can add a "Not working right now" line to the context; the suite has no probes.
            let sent = kit.request.turnContext.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("Not working right now") }.joined(separator: "\n")
            let digest = SHA256.hash(data: Data((kit.request.system + "\u{0}" + sent).utf8)).map { String(format: "%02x", $0) }.joined().prefix(12)
            XCTAssertEqual("\(kit.tools.map(\.name).joined(separator: ",")) \(digest)", scenario.expected, "\(scenario.words) @ \(scenario.window)")
            XCTAssertFalse(kit.request.system.contains("Not working right now"), "what probes find changes between turns, so it rides the context and the cached prompt holds")
        }
    }

    func testSmallTalkGetsNoScreenNotesNoGuidanceAndKeepsItsTools() async throws {
        for words in ["hey", "thanks!", "Hey, can you hear?"] {
            let (kit, root) = try await turn(words)
            defer { try? FileManager.default.removeItem(at: root) }
            XCTAssertFalse(kit.request.system.contains("screen_context"), words)
            XCTAssertFalse(kit.request.system.contains(DesktopWorkflows.guidance), words)
            XCTAssertFalse(kit.request.system.contains("Available skills"), words)
            XCTAssertFalse(kit.request.turnContext.contains("screen_context"), words)
            XCTAssertFalse(kit.request.turnContext.contains(String(DesktopWorkflows.guidance.prefix(80))), words)
            XCTAssertFalse(kit.request.turnContext.contains("rewrite-on-screen"), words)
            XCTAssertFalse(kit.tools.map(\.name).contains("screen_context"), "the screen tool is behind find_tools")
        }
    }

    func testThePromptIsTheSameForEveryKindOfTurnAndOnlyTheContextChanges() async throws {
        let (hey, rootA) = try await turn("hey"), (calendar, rootB) = try await turn("what meetings do I have tomorrow?"), (_, rootC) = try await turn("what's on my screen?")
        defer { for root in [rootA, rootB, rootC] { try? FileManager.default.removeItem(at: root) } }
        XCTAssertEqual(hey.request.system, calendar.request.system.replacingOccurrences(of: ", computer (see and control Mac apps)", with: ""), "only the named computer tool differs, because small talk does not offer it")
        XCTAssertEqual(hey.tools.map(\.name), calendar.tools.map(\.name))
        XCTAssertFalse(calendar.request.turnContext.contains(String(DesktopWorkflows.guidance.prefix(80))))
        XCTAssertEqual(Set(hey.tools.map(\.name)).intersection(["files", "web", "calendar", "reminders"]), ["files", "web", "calendar", "reminders"], "the same core tools are direct every turn")
    }

    func testTheSkillIndexIsSortedTheSameBytesForAnyWordsAndSitsBeforeTheMemoryBlock() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        await core.refreshSkills()
        let memory = "\nWhat I remember: the user's boat is Marigold."
        func system(_ words: String, window: Int) async -> String {
            let local = DeferredBackend(contextSize: window) { LocalBackend.apple }
            return await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user(words)], turnContext: "", userWords: words, taskID: nil, memory: memory, stop: {}).request.system
        }
        let names = core.enabledSkills.map(\.name)
        XCTAssertFalse(names.isEmpty)
        let index = RickSkill.index(of: core.enabledSkills, contextTokens: 16_384, describing: true)
        let first = await system("hey", window: 16_384), second = await system("rewrite this paragraph, then move report.pdf to Archive", window: 16_384)
        let range = try XCTUnwrap(first.range(of: index))
        XCTAssertEqual(first[..<range.upperBound], second[..<range.upperBound], "everything up to and including the index is the same bytes for different words")
        XCTAssertTrue(first.hasSuffix(memory) && second.hasSuffix(memory), "memory stays last")
        XCTAssertLessThan(range.upperBound, try XCTUnwrap(first.range(of: memory)).lowerBound)
        XCTAssertEqual(index.split(separator: "\n").dropFirst().map { String($0.split(separator: ":")[0]) }, names.sorted())
        let small = await system("hey", window: 8_192)
        XCTAssertTrue(small.contains(RickSkill.index(of: core.enabledSkills, contextTokens: 8_192, describing: false)), "a small window gets names only")
        XCTAssertFalse(small.contains("Rewrite selected or identified text"))
        for skill in core.skillCatalog { try await core.setSkillEnabled(skill.name, false) }
        let none = await system("hey", window: 16_384)
        XCTAssertFalse(none.contains("Skills: call read_skill"), "no enabled skill, no index")
    }

    func testDesktopWordsBringTheGuidanceTheScreenToolAndFittingSkills() async throws {
        for words in ["what's on my screen?", "rewrite this paragraph", "click the blue button in Safari"] {
            let (kit, root) = try await turn(words)
            defer { try? FileManager.default.removeItem(at: root) }
            XCTAssertTrue(kit.request.turnContext.contains(String(DesktopWorkflows.guidance.prefix(80))), words)
            XCTAssertTrue(kit.request.turnContext.contains("screen_context"), words)
            XCTAssertTrue(kit.request.turnContext.contains("com.apple.dt.Xcode"), words)
            XCTAssertTrue(kit.tools.map(\.name).contains("screen_context"), words)
            XCTAssertFalse(kit.request.system.contains(DesktopWorkflows.guidance), words)
            XCTAssertNil(kit.request.budget, "a desktop turn rides the standard budget: \(words)")
        }
        let (plain, plainRoot) = try await turn("what meetings do I have tomorrow?")
        defer { try? FileManager.default.removeItem(at: plainRoot) }
        XCTAssertNil(plain.request.budget, "other turns keep the defaults")
        let (rewrite, root) = try await turn("rewrite this paragraph")
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(rewrite.request.turnContext.contains("rewrite-on-screen") && !rewrite.request.turnContext.contains("move-items"))
    }

    func testTheCoreToolsAreDirectForTheirTasksAndSkillsAreNamedOnlyWhenTheyFit() async throws {
        for (words, tool) in [("what meetings do I have tomorrow?", "calendar"), ("move report.pdf to Archive", "files"), ("search the news about Swift", "web")] {
            let (kit, root) = try await turn(words)
            defer { try? FileManager.default.removeItem(at: root) }
            XCTAssertTrue(kit.tools.map(\.name).contains(tool), words)
            XCTAssertFalse(kit.request.turnContext.contains("rewrite-on-screen") || kit.request.turnContext.contains("enter-text"), words)
        }
        let (move, root) = try await turn("move report.pdf to Archive")
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(move.request.turnContext.contains("move-items"))
    }

    func testUseToolNeedsAFindToolsCallAndTheScreenToolRefusesATurnThatDidNotAsk() async throws {
        func run<T: Tool>(_ tool: T, _ json: String) async throws -> String { String(describing: try await tool.call(arguments: T.Arguments(GeneratedContent(json: json)))) }
        let (kit, root) = try await turn("hey", window: 2_048)
        defer { try? FileManager.default.removeItem(at: root) }
        let use = try XCTUnwrap(kit.tools.first { $0.name == "use_tool" }), find = try XCTUnwrap(kit.tools.first { $0.name == "find_tools" })
        do { _ = try await run(use, #"{"tool":"clipboard","argumentsJSON":"{}"}"#); XCTFail("use_tool ran a tool find_tools never showed") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Run find_tools")) }
        _ = try await run(find, #"{"query":"clipboard","offset":0}"#)
        _ = try await run(use, #"{"tool":"clipboard","argumentsJSON":"{\"action\":\"read\"}"}"#)

        let (greeting, greetingRoot) = try await turn("hey", window: 200_000)
        defer { try? FileManager.default.removeItem(at: greetingRoot) }
        XCTAssertTrue(greeting.tools.map(\.name).contains("screen_context"), "a large window lists the screen tools from the first message, so the list never changes; the tool itself still refuses a turn that did not ask")
        let (big, bigRoot) = try await turn("hey", window: 200_000)
        defer { try? FileManager.default.removeItem(at: bigRoot) }
        let screen = try XCTUnwrap(big.tools.first { $0.name == "screen_context" })
        do { _ = try await run(screen, #"{"question":"can you hear","bundleID":""}"#); XCTFail("read the screen on a question that did not ask") }
        catch { XCTAssertEqual(error.localizedDescription, "Only reads the screen when you ask about it.") }
    }

    private struct IdleTimeline: TimelineSearching {
        func search(_ query: String, from: Date?, to: Date?, app: String?, limit: Int) async throws -> TimelineSearchResult { TimelineSearchResult(hits: [], keywordOnly: false) }
        func frame(id: Int64) async throws -> TimelineFrame? { nil }
    }

    func testScreenToolsAndScheduleArePinnedOnlyOnceTheConversationIsAboutThePastOrLater() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-kit-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let core = RickCore(database: try RickDatabase.inMemory(), home: home, timeline: IdleTimeline())
        core.screenHint = { "" }
        func turn(_ words: String, window: Int = 8_192) async -> TurnKit {
            await core.turnKit(source: .notch, local: DeferredBackend(contextSize: window) { LocalBackend.apple }, localSeesImages: false, model: ModelArgument("local"), messages: [.user(words)], turnContext: "",
                               userWords: words, taskID: nil, waits: core.waitStore, stop: {})
        }
        let screen: Set = ["timeline"]
        let chat = await turn("hey")
        XCTAssertTrue(chat.request.system.contains(SystemPrompt.screenHistory), "one line tells Rick the timeline exists")
        XCTAssertTrue(screen.isDisjoint(with: Set(chat.tools.map(\.name))) && !chat.tools.map(\.name).contains("schedule"))
        let past = await turn("what did I do yesterday afternoon?")
        XCTAssertTrue(screen.isSubset(of: Set(past.tools.map(\.name))), "pinned direct on an 8K window")
        XCTAssertFalse(past.request.system.contains(SystemPrompt.screenHistory), "pinned, so the hint is not repeated")
        let later = await turn("remind me to call Sam in an hour")
        XCTAssertTrue(later.tools.map(\.name).contains("schedule"))
        let both = await turn("what did I do yesterday, and remind me to review it tomorrow")
        let direct = both.tools.map(\.name)
        XCTAssertTrue(screen.isSubset(of: Set(direct)) && direct.contains("schedule"), "both pins fit an 8K window's tool budget: \(direct)")
    }

    private func largeKit(_ core: RickCore, window: Int, messages: [NeutralMessage], words: String, skill: RickSkill? = nil, plan: SkillMCPPlan? = nil) async -> TurnKit {
        await core.turnKit(source: .notch, local: DeferredBackend(contextSize: window) { LocalBackend.apple }, localSeesImages: false, model: ModelArgument("local"), windows: [window], messages: messages, turnContext: "Now: noon.", userWords: words,
                           taskID: nil, readOnly: DesktopRequestPolicy.requiresReadOnly(words), waits: core.waitStore, skill: skill, plan: plan, stop: {})
    }

    private func listing(_ kit: TurnKit) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try kit.tools.map { [$0.name, $0.description, String(decoding: try encoder.encode($0.parameters), as: UTF8.self)].joined(separator: "|") }.joined(separator: "\n")
    }

    /// The model's prompt cache is keyed on the tool list and the system text, so from `SystemPrompt.largeFrom` up neither may change with the message.
    func testALargeWindowSendsTheSameToolsAndPromptOnEveryTurnWhateverTheMessage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-kit-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let core = RickCore(database: try RickDatabase.inMemory(), home: home, timeline: IdleTimeline())
        core.screenHint = { "" }
        core.delegate = NoTasks()
        await core.refreshSkills()
        let skill = try XCTUnwrap(core.enabledSkills.first)
        let info = MCPToolInfo(name: "echo", description: "Echo a value", schema: .object(["type": .string("object")]))
        let mcp = SkillMCPPlan(tools: [SkillMCPPlan.Selection(server: "fixture", info: info)], unavailable: [])
        let turns: [(words: String, skill: RickSkill?, plan: SkillMCPPlan?)] = [("hey", nil, nil), ("click the Save button", nil, nil), ("what did I do yesterday", nil, nil), ("remind me at 5", nil, nil),
                                                                              ("draft only: write a reply to Sam, don't change anything", nil, nil), ("use the skill on this", skill, nil), ("$fixture echo hi", skill, mcp), ("thanks", nil, nil)]
        for window in [SystemPrompt.largeFrom, 100_000, 200_000] {
            var transcript: [NeutralMessage] = []
            var systems: [String] = [], lists: [String] = [], names: [String] = []
            for turn in turns {
                transcript.append(.user(turn.words))
                let kit = await largeKit(core, window: window, messages: transcript, words: turn.words, skill: turn.skill, plan: turn.plan)
                systems.append(kit.request.system); lists.append(try listing(kit)); names.append(kit.tools.map(\.name).joined(separator: ","))
                kit.computer.finish()
                let alone = await largeKit(core, window: window, messages: [.user(turn.words)], words: turn.words, skill: turn.skill, plan: turn.plan)
                XCTAssertEqual(alone.request.system, systems[0], "\(turn.words) @ \(window), as the first message of a chat")
                XCTAssertEqual(try listing(alone), lists[0], "\(turn.words) @ \(window), as the first message of a chat")
                alone.computer.finish()
            }
            XCTAssertEqual(Set(systems).count, 1, "the system text changed with the message @ \(window)")
            XCTAssertEqual(Set(lists).count, 1, "the tool list changed with the message @ \(window)")
            XCTAssertTrue(Set(names[0].split(separator: ",").map(String.init)).isSuperset(of: ["computer", "screen_context", "desktop_worker", "board", "schedule", "timeline"]), "@ \(window): \(names[0])")
            print("STABLE LIST @ \(window):", names[0])
        }
    }

    func testAReadOnlyTurnListsEveryToolAndRefusesTheChangesWhenTheyAreCalled() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        core.delegate = NoTasks()
        let quiet = await largeKit(core, window: 200_000, messages: [.user("draft only: reply to Sam")], words: "draft only: reply to Sam")
        let normal = await largeKit(core, window: 200_000, messages: [.user("reply to Sam")], words: "reply to Sam")
        defer { quiet.computer.finish(); normal.computer.finish() }
        XCTAssertEqual(try listing(quiet), try listing(normal))
        XCTAssertEqual(quiet.request.system, normal.request.system)
        XCTAssertTrue(quiet.request.turnContext.contains(DesktopRequestPolicy.guidance) && !quiet.request.system.contains(DesktopRequestPolicy.guidance) && !normal.request.turnContext.contains(DesktopRequestPolicy.guidance))
        func tool<T: Tool>(_ name: String, as: T.Type = T.self) throws -> T { try XCTUnwrap(quiet.tools.first { $0.name == name } as? T) }
        let said = [
            try await tool("clipboard", as: ClipboardTool.self).call(arguments: ClipboardArguments(GeneratedContent(json: #"{"action":"write","text":"x"}"#))),
            try await tool("shell", as: ShellTool.self).call(arguments: ShellArguments(GeneratedContent(json: #"{"command":"touch x"}"#))),
            try await tool("task", as: TaskTool.self).call(arguments: TaskArguments(GeneratedContent(json: #"{"op":"start","brief":"Sort my files"}"#))),
            try await tool("board", as: BoardTool.self).call(arguments: BoardArguments(GeneratedContent(json: #"{"clear":["all"]}"#)))
        ]
        for reply in said { XCTAssertTrue(reply.contains("nothing was changed"), reply) }
        do { _ = try await tool("desktop_worker", as: DesktopWorkerTool.self).call(arguments: DesktopWorkerArguments(GeneratedContent(json: #"{"task":"type hello"}"#))); XCTFail("worker started") }
        catch { XCTAssertTrue(error.localizedDescription.contains("read_only_boundary")) }
    }

    func testASkillsMCPToolsStayOutOfALargeWindowsListAndAreReachedThroughCallMCPTool() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let info = MCPToolInfo(name: "echo", description: "Echo a value", schema: .object(["type": .string("object")]))
        let plan = SkillMCPPlan(tools: [SkillMCPPlan.Selection(server: "fixture", info: info)], unavailable: ["other (disabled)"])
        let plain = await largeKit(core, window: 200_000, messages: [.user("hi")], words: "hi")
        let skilled = await largeKit(core, window: 200_000, messages: [.user("hi")], words: "hi", plan: plan)
        let small = await largeKit(core, window: 8_192, messages: [.user("hi")], words: "hi", plan: plan)
        defer { plain.computer.finish(); skilled.computer.finish(); small.computer.finish() }
        XCTAssertFalse(skilled.tools.map(\.name).contains { $0.hasPrefix("mcp_") }, "a `$skill` tool would sit mid-list and restart the cache")
        XCTAssertEqual(Set(skilled.tools.map(\.name)), Set(plain.tools.map(\.name)), "the two generic MCP tools are listed whether or not this turn's skill has MCP tools")
        XCTAssertTrue(plain.tools.map(\.name).contains("find_mcp_tools") && plain.tools.map(\.name).contains("call_mcp_tool"))
        XCTAssertEqual(skilled.request.system, plain.request.system)
        XCTAssertTrue(skilled.request.turnContext.contains("fixture") && skilled.request.turnContext.contains("other (disabled)"))
        XCTAssertTrue(small.tools.map(\.name).contains("mcp_fixture_echo"), "a small window keeps the direct tool")
    }
}
