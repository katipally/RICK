@testable import Rick
import CryptoKit
import Foundation
import FoundationModels
import RChat
import REngine
import RHome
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
            XCTAssertEqual(cli.request.toolsAllowed, notch.request.toolsAllowed, words)
            XCTAssertTrue(cli.tools.map(\.name).contains("start_task"), "the command line can hand work off like the Notch")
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
        XCTAssertEqual(task, notch.subtracting(["start_task", "tasks"]).union(["ask_user"]), "a background task asks the person but cannot start more tasks")
        XCTAssertEqual(routine, notch.subtracting(["start_task", "tasks"]), "a routine has no one to ask and no one to report to")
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
        XCTAssertEqual(described.request.budget, .desktop, "the routine's own words make it desktop work, so it gets the desktop budget and guidance")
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
        XCTAssertTrue(external.isDisjoint(with: ["computer", "screen_context", "desktop_worker", "window_dom", "start_task", "tasks", "ask_user", "wait_until", "render_ui", "update_ui", "find_tools", "use_tool"]))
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
        XCTAssertTrue(cloud.tools.map(\.name).contains("render_ui") && cloud.tools.map(\.name).contains("update_ui"))
        XCTAssertFalse(small.tools.map(\.name).contains("render_ui"))
        XCTAssertTrue(small.system.contains("render_ui"), "a deferred card tool is still named so find_tools can be asked for it")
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
        XCTAssertTrue(plain.request.system.contains("Mac app control") && plain.tools.map(\.name).contains("use_tool"), "still offered, so find_tools can be asked for it")
        XCTAssertFalse(plain.request.system.contains("screen_context"), "a screen tool named in the prompt invites a call on turns about something else")
        XCTAssertTrue(desktop.tools.map(\.name).contains("computer"))
        let earlier = NeutralMessage(role: .assistant, content: [.tool(ToolStep(id: "1", name: "computer", argument: "apps", status: .done, result: "ok"))])
        let followUp = await kit("yes do that", messages: [.user("click the Notes window"), earlier, .user("yes do that")])
        XCTAssertTrue(followUp.tools.map(\.name).contains("computer"), "a turn that continues desktop work keeps the tools")
        let later = await kit("what is on my calendar", messages: [.user("click the Notes window"), earlier, .user("ok"), .assistant("done"), .user("what is on my calendar")])
        XCTAssertTrue(later.tools.map(\.name).contains("computer"), "one desktop message adds the tools for the rest of the conversation, so the list changes at most once")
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
        let hint = "App used before Rick, bundleID (JSON): \"com.apple.dt.Xcode\"\nThis is only the app's identity, not a screen observation or permission to act."
        let scenarios: [(words: String, window: Int, expected: String)] = [
            ("hey", 4_096, "false files,web,find_tools,use_tool f587ffb80313"),
            ("what's on my calendar tomorrow", 4_096, "true files,web,find_tools,use_tool f587ffb80313"),
            ("what's on my screen?", 16_384, "true files,web,calendar,reminders,remember,shell,apps,browse,forget,contacts,clipboard,computer,screen_context,desktop_worker,find_tools,use_tool 8184598d210c"),
            ("what's on my calendar tomorrow", 8_192, "true files,web,calendar,reminders,remember,find_tools,use_tool d4e8e96a83b1"),
            ("open Safari", 8_192, "true files,web,calendar,reminders,remember,find_tools,use_tool 9f5f4710c4d9"),
            ("hey", 16_384, "false files,web,calendar,reminders,remember,shell,apps,browse,forget,contacts,clipboard,find_tools,use_tool d0e0452a37d5")
        ]
        for scenario in scenarios {
            let local = DeferredBackend(contextSize: scenario.window) { LocalBackend.apple }
            let context = "Now: Mon 2026-11-02 10:05 America/Los_Angeles." + (TurnIntent.classify(scenario.words) == .desktop ? "\n" + hint : "")
            let kit = await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user(scenario.words)], turnContext: context, userWords: scenario.words,
                                         taskID: nil, stop: {})
            // What the probes find on this Mac can add a "Not working right now" line; the suite has no probes.
            let system = kit.request.system.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("Not working right now") }.joined(separator: "\n")
            let digest = SHA256.hash(data: Data((system + "\u{0}" + kit.request.turnContext).utf8)).map { String(format: "%02x", $0) }.joined().prefix(12)
            XCTAssertEqual("\(kit.request.toolsAllowed) \(kit.tools.map(\.name).joined(separator: ",")) \(digest)", scenario.expected, "\(scenario.words) @ \(scenario.window)")
        }
    }

    func testSmallTalkGetsNoScreenNotesNoGuidanceAndMayNotCallTools() async throws {
        for words in ["hey", "thanks!", "Hey, can you hear?"] {
            let (kit, root) = try await turn(words)
            defer { try? FileManager.default.removeItem(at: root) }
            XCTAssertFalse(kit.request.toolsAllowed, words)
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
        let (hey, rootA) = try await turn("hey"), (calendar, rootB) = try await turn("what meetings do I have tomorrow?"), (screen, rootC) = try await turn("what's on my screen?")
        defer { for root in [rootA, rootB, rootC] { try? FileManager.default.removeItem(at: root) } }
        XCTAssertEqual(hey.request.system, calendar.request.system)
        XCTAssertEqual(hey.tools.map(\.name), calendar.tools.map(\.name))
        XCTAssertTrue(calendar.request.toolsAllowed && screen.request.toolsAllowed)
        XCTAssertFalse(calendar.request.turnContext.contains(String(DesktopWorkflows.guidance.prefix(80))))
        XCTAssertEqual(Set(hey.tools.map(\.name)).intersection(["files", "web", "calendar", "reminders"]), ["files", "web", "calendar", "reminders"], "the same core tools are direct every turn")
    }

    func testDesktopWordsBringTheGuidanceTheScreenToolAndFittingSkills() async throws {
        for words in ["what's on my screen?", "rewrite this paragraph", "click the blue button in Safari"] {
            let (kit, root) = try await turn(words)
            defer { try? FileManager.default.removeItem(at: root) }
            XCTAssertTrue(kit.request.toolsAllowed, words)
            XCTAssertTrue(kit.request.turnContext.contains(String(DesktopWorkflows.guidance.prefix(80))), words)
            XCTAssertTrue(kit.request.turnContext.contains("screen_context"), words)
            XCTAssertTrue(kit.request.turnContext.contains("com.apple.dt.Xcode"), words)
            XCTAssertTrue(kit.tools.map(\.name).contains("screen_context"), words)
            XCTAssertFalse(kit.request.system.contains(DesktopWorkflows.guidance), words)
            XCTAssertEqual(kit.request.budget, .desktop, "a desktop turn gets the larger budget: \(words)")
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

        let (big, bigRoot) = try await turn("hey", window: 200_000)
        defer { try? FileManager.default.removeItem(at: bigRoot) }
        let screen = try XCTUnwrap(big.tools.first { $0.name == "screen_context" })
        do { _ = try await run(screen, #"{"question":"can you hear","bundleID":""}"#); XCTFail("read the screen on a greeting") }
        catch { XCTAssertEqual(error.localizedDescription, "Only reads the screen when you ask about it.") }
    }
}
