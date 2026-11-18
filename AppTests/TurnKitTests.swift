import RComputer
@testable import Rick
import CryptoKit
import Foundation
import FoundationModels
import RApps
import RChat
import REngine
import RHome
import RMCP
import RModels
import RStore
import RTools
import XCTest
import os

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
    private func makeCore() throws -> (RickCore, URL) { try Self.makeCore() }

    static func makeCore(onDeviceGate: OnDeviceGate = OnDeviceGate(underPressure: { false }), appMapDefaults: [AppMap] = AppMapStore.bundled) throws -> (RickCore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-kit-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let core = RickCore(database: try RickDatabase.inMemory(), home: home, onDeviceGate: onDeviceGate, appMapDefaults: appMapDefaults)
        core.screenHint = { "" }
        return (core, root)
    }

    /// What the model reads about the tools it has to find: the bridge's description, which names the deferred ones.
    private func bridge(_ kit: TurnKit) -> String { kit.tools.first { $0.name == "find_tools" }?.description ?? "" }

    private func kit(_ core: RickCore, window: Int) async -> TurnKit {
        let local = DeferredBackend(contextSize: window) { LocalBackend.apple }
        return await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("hi")], turnContext: "", userWords: "hi",
                                  taskID: nil)
    }

    func testRoutePlansReadTheKeysRickHoldsAndAKeyAddedOutsideIsPickedUpWhenATurnIsNear() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        try core.setModelChain([ChainEntry(route: .cloud(.openai)), ChainEntry(route: .local)])
        try core.setConsent(.openai, granted: true)
        let local = DeferredBackend(contextSize: 4_096) { LocalBackend.apple }
        func first() async -> Int { await core.primaryWindow(local: local, localSeesImages: false) }
        var window = await first()
        XCTAssertEqual(window, 4_096, "no key, so the chain's first usable hop is this Mac")
        try CloudProvider.keychain.save("sk-outside-\(UUID().uuidString)", for: CloudProvider.openai.rawValue)
        defer { try? CloudProvider.keychain.delete(CloudProvider.openai.rawValue) }
        window = await first()
        XCTAssertEqual(window, 4_096, "a plan never reads the Keychain: it uses what Rick already holds")
        await core.refreshKeyedProviders()
        XCTAssertTrue(core.keyedProviders.contains(.openai))
        window = await first()
        XCTAssertNotEqual(window, 4_096, "the key is used once it has been noticed")
        try CloudProvider.keychain.delete(CloudProvider.openai.rawValue)
        await core.refreshKeyedProviders()
        XCTAssertFalse(core.keyedProviders.contains(.openai))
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
        XCTAssertTrue(bridge(small).contains("chat_search") && bridge(small).contains("brief"), "named in the list find_tools opens")
    }

    func testChatSearchGoesOnlyToInteractiveTurnsNeverTasksRoutinesOrOutsideCallers() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        core.chatSearch = SessionManager(database: try RickDatabase.inMemory())
        let local = DeferredBackend(contextSize: 200_000) { LocalBackend.apple }
        for source in TurnSource.allCases where source != .mcp {
            let kit = await core.turnKit(source: source, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("hi")], turnContext: "", userWords: "hi", taskID: nil)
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
        XCTAssertTrue(bridge(small).contains("More tools") && !large.request.system.contains("More tools"), "the deferred names ride the bridge, not the system text")
        XCTAssertTrue(largeNames.contains("find_tools") && !largeNames.contains("use_tool"))
        XCTAssertFalse(bridge(large).contains("More tools"))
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
        XCTAssertTrue(bridge(small).contains("generate_image"), "deferred, but named in the find_tools description")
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
            await core.turnKit(source: source, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user(words)], turnContext: "Now: noon.", userWords: words, intentWords: intentWords, taskID: taskID)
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

    func testAnyAttendedTurnCanPointButReadOnlyAndUnattendedOnesCannot() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        core.delegate = NoTasks()
        let local = DeferredBackend(contextSize: 200_000) { LocalBackend.apple }
        func kit(_ source: TurnSource, readOnly: Bool = false) async -> TurnKit {
            await core.turnKit(source: source, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("where is the export button")], turnContext: "Now: noon.", userWords: "where is the export button", taskID: nil, readOnly: readOnly)
        }
        let notch = await kit(.notch)
        for source in [TurnSource.notch, .voice] {
            let attended = await kit(source)
            XCTAssertTrue(attended.request.system.contains(SystemPrompt.board), "\(source): a window that lists the tool holds its rule in the prompt")
            XCTAssertFalse(attended.request.turnContext.contains(SystemPrompt.board), "\(source)")
        }
        let readOnly = await kit(.notch, readOnly: true)
        XCTAssertEqual(readOnly.request.system, notch.request.system, "a read-only request does not change the cached prompt")
        XCTAssertTrue(readOnly.request.turnContext.contains(DesktopRequestPolicy.guidance), "it says the board is refused")
        let task = await kit(.routine)
        XCTAssertFalse(task.request.system.contains(SystemPrompt.board) || task.request.turnContext.contains(SystemPrompt.board), "an unattended turn has no board")
    }

    func testAFactThatStaysTrueIsSentOnlyWhenItChanges() {
        let was = ["Now: noon.\nApp used before Rick, bundleID (JSON): \"a\"\nThis is only the app's identity."]
        func changed(_ line: String, since earlier: [String]) -> String {
            RickCore.changed(line, prefix: "App used before Rick", gone: "App used before Rick: none.", since: earlier)
        }
        let hint = "App used before Rick, bundleID (JSON): \"a\"\nThis is only the app's identity."
        XCTAssertEqual(changed(hint, since: []), hint, "nothing earlier, so it is sent")
        XCTAssertEqual(changed(hint, since: was), "", "the same app is not repeated")
        let other = "App used before Rick, bundleID (JSON): \"b\"\nThis is only the app's identity."
        XCTAssertEqual(changed(other, since: was), other)
        XCTAssertEqual(changed(other, since: was + [other]), "", "the latest earlier line is the one compared")
        XCTAssertEqual(changed("", since: was), "App used before Rick: none.", "a line that went away is cleared, not left standing")
        XCTAssertEqual(changed("", since: was + ["App used before Rick: none."]), "")
        XCTAssertEqual(changed("", since: []), "")
        XCTAssertEqual(RickCore.earlierContexts([.user("a"), .assistant("b")], folded: false), [])
        var carried = NeutralMessage.user("a"); carried.context = "Now: noon."
        XCTAssertEqual(RickCore.earlierContexts([carried], folded: false), ["Now: noon."])
        XCTAssertEqual(RickCore.earlierContexts([carried], folded: true), [], "a folded chat repeats everything, since the model no longer reads the early messages")
    }

    func testALaterMessageCarriesTheAppInFrontButNotAMemoryAnEarlierOneCarried() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await core.toolSystem.memory?.remember("The user cat is named Pixel.", source: "remember cat")
        core.screenHint = { "App used before Rick, bundleID (JSON): \"com.apple.mail\"\nThis is only the app's identity." }
        let local = DeferredBackend(contextSize: 200_000) { LocalBackend.apple }
        func context(_ history: [NeutralMessage], fold: String? = nil) async -> String {
            let words = "tell me about my cat"
            return await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: history + [.user(words)], turnContext: "Now: noon.", userWords: words, taskID: nil, memory: "", foldSummary: fold).request.turnContext
        }
        let first = await context([])
        XCTAssertTrue(first.contains("Pixel") && first.contains("com.apple.mail"))
        var earlier = NeutralMessage.user("hi")
        earlier.context = first
        let history = [earlier, .assistant("hello")]
        let second = await context(history)
        XCTAssertTrue(second.contains("com.apple.mail"), "an earlier message is replayed without its app line, so each message carries its own")
        XCTAssertFalse(second.contains("Pixel"), second)
        let refolded = await context(history, fold: "They said hi.")
        XCTAssertTrue(refolded.contains("Pixel") && refolded.contains("com.apple.mail"), "a fold hides the early messages, so nothing is left out")
        core.screenHint = { "App used before Rick, bundleID (JSON): \"com.apple.Safari\"\nThis is only the app's identity." }
        let moved = await context(history)
        XCTAssertTrue(moved.contains("com.apple.Safari") && !moved.contains("Pixel"))
    }

    func testAnAppPlaybookFollowsALearnedRouteAndASelectedSkillAndLeavesTheCachedPromptAlone() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let words = "send an email to Sam about lunch"
        func kit(front: String, words: String = words, window: Int = 200_000, skill: RickSkill? = nil) async -> TurnKit {
            await core.turnKit(source: .notch, local: DeferredBackend(contextSize: window) { LocalBackend.apple }, localSeesImages: false, model: ModelArgument("local"), windows: [window], messages: [.user(words)], turnContext: "Now: noon.", userWords: words, taskID: nil, skill: skill, memory: "", front: front)
        }
        let plain = await kit(front: "", words: "hi"), mail = await kit(front: "Mail")
        XCTAssertFalse(plain.request.turnContext.contains("Notes on this Mac"), "nothing in a greeting calls for one")
        XCTAssertTrue(mail.request.turnContext.contains("com.apple.mail"))
        XCTAssertEqual(plain.request.system, mail.request.system, "the playbook rides the turn, never the cached prompt")
        let tiny = await kit(front: "Mail", words: "hi", window: 4_096)
        XCTAssertTrue(tiny.request.turnContext.contains("Notes on this Mac") && !tiny.request.turnContext.contains("Pitfalls:"), "a small window gets the first lines of the note")
        XCTAssertTrue(mail.request.turnContext.contains("Pitfalls:"))
        let step = PlanState.Item(step: "Send it", status: .completed, check: nil, proof: .checked("saw it"), actions: [.init(tool: "mail", arguments: "{\"action\":\"send\"}", app: "Mail")])
        let state = PlanState()
        state.replace([step])
        core.routes.save(goal: words, completion: try XCTUnwrap(state.completion), isSensitive: { _ in false })
        let both = (await kit(front: "Mail")).request.turnContext
        let route = try XCTUnwrap(both.range(of: "A route that worked before")), playbook = try XCTUnwrap(both.range(of: "Notes on this Mac"))
        XCTAssertLessThan(route.lowerBound, playbook.lowerBound, "a route proven on this Mac comes before the shipped notes")
        let skill = try RickSkill.parse("---\nname: send-it\ndescription: Use for mail.\n---\nSKILLBODY")
        let withSkill = (await kit(front: "Mail", skill: skill)).request.turnContext
        XCTAssertLessThan(try XCTUnwrap(withSkill.range(of: "SKILLBODY")).lowerBound, try XCTUnwrap(withSkill.range(of: "Notes on this Mac")).lowerBound)
        _ = root
    }

    func testALargeWindowHoldsTheDesktopRulesInItsPromptAndAMessageCarriesNone() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = DeferredBackend(contextSize: 200_000) { LocalBackend.apple }
        let rules = RickCore.ruleText([.board, .computer], window: 200_000)
        for words in ["hey", "what's on my screen?", "click the blue button in the window"] {
            let kit = await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user(words)], turnContext: "Now: noon.", userWords: words, taskID: nil)
            XCTAssertTrue(kit.request.system.contains(rules), words)
            XCTAssertEqual(kit.request.turnContext, "Now: noon.", "\(words): the context is only what changes")
            kit.computer.finish()
        }
        let small = DeferredBackend(contextSize: 200_000) { LocalBackend.apple }
        let desktop = await core.turnKit(source: .notch, local: small, localSeesImages: false, model: ModelArgument("local"), windows: [200_000, 2_048], messages: [.user("what's on my screen?")], turnContext: "Now: noon.", userWords: "what's on my screen?", taskID: nil)
        let fallback = desktop.fits.fit(window: 2_048)
        XCTAssertTrue(fallback.system.contains(String(DesktopWorkflows.guidance(contextTokens: 2_048).prefix(80))), "a fallback on a desktop turn keeps the method the first target's prompt held")
        desktop.computer.finish()
    }

    func testOnlyTheDifferencesASourceRequiresChangeTheTools() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        core.delegate = NoTasks()
        let local = DeferredBackend(contextSize: 200_000) { LocalBackend.apple }
        func names(_ source: TurnSource) async -> Set<String> {
            Set(await core.turnKit(source: source, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("hi")], turnContext: "", userWords: "hi", taskID: "t_1").tools.map(\.name))
        }
        let notch = await names(.notch), task = await names(.task), routine = await names(.routine)
        XCTAssertEqual(task, notch.subtracting(["task", "agents"]).subtracting(TurnIntent.selfControlTools).union(["ask_user"]), "a background task asks the person but cannot start more tasks, manage agents or change Rick itself")
        XCTAssertEqual(routine, notch.subtracting(["task", "agents", "board", "walkthrough"]).subtracting(TurnIntent.selfControlTools), "a routine has no one to ask, no one to report to, no screen to mark and no say over Rick's own settings")
    }

    func testARoutinesStoredPromptPicksItsIntentEvenThoughItIsNotTheUsersWords() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = DeferredBackend(contextSize: 8_192) { LocalBackend.apple }
        func kit(intentWords: String?) async -> TurnKit {
            await core.turnKit(source: .routine, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("Run the routine.")], turnContext: "", userWords: "", intentWords: intentWords, taskID: "t_r")
        }
        let bare = await kit(intentWords: nil), described = await kit(intentWords: "click the save button in Notes")
        XCTAssertNil(bare.request.budget)
        XCTAssertNil(described.request.budget, "the standard budget is already sized for desktop work, so the routine's own words only add the desktop guidance")
        XCTAssertTrue(described.request.turnContext.contains(String(DesktopWorkflows.guidance(contextTokens: 8_192).prefix(80))))
        XCTAssertFalse(bare.request.turnContext.contains(String(DesktopWorkflows.guidance(contextTokens: 8_192).prefix(80))))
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
        let listed = try await sessions.segments(includeAutomation: true).items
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
        XCTAssertTrue(external.isDisjoint(with: ["computer", "screen_context", "desktop_worker", "window_dom", "task", "ask_user", "wait_until", "card", "update_plan", "board", "walkthrough", "find_tools", "use_tool"]))
        for skill in core.skillCatalog { try await core.setSkillEnabled(skill.name, false) }
        let withoutSkills = Set(await core.externalTools(taskID: nil, caller: "test").map(\.name))
        XCTAssertFalse(withoutSkills.contains("read_skill"), "a skill that is off is not readable from outside either")
    }

    func testAFallbackWindowGetsItsOwnToolsPromptAndResultBudget() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = DeferredBackend(contextSize: 2_048) { LocalBackend.apple }
        let kit = await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), windows: [200_000, 2_048], messages: [.user("hi")], turnContext: "", userWords: "hi",
                                     taskID: nil)
        let cloud = kit.fits.fit(window: 200_000), small = kit.fits.fit(window: 2_048)
        XCTAssertEqual(kit.tools.map(\.name), cloud.tools.map(\.name))
        XCTAssertEqual(kit.request.system, cloud.system)
        XCTAssertFalse(cloud.tools.map(\.name).contains("use_tool"))
        XCTAssertTrue(small.tools.map(\.name).contains("use_tool") && small.tools.first { $0.name == "find_tools" }?.description.contains("More tools") == true)
        XCTAssertLessThan(small.tools.count, cloud.tools.count)
        XCTAssertTrue(cloud.tools.map(\.name).contains("card"))
        XCTAssertFalse(small.tools.map(\.name).contains("card"))
        XCTAssertTrue(small.tools.first { $0.name == "find_tools" }?.description.contains("card") == true, "a deferred card tool is still named so it can be called")
        XCTAssertEqual(kit.fits.adapt(window: 2_048, request: kit.request).system, small.system)
        XCTAssertTrue(cloud.system.contains(SystemPrompt.board) && small.system.contains(SystemPrompt.board), "a fallback keeps the board rule the first target's prompt holds")
        XCTAssertFalse(small.system.contains("screen_context"), "and not the computer method on a turn about something else")
        XCTAssertEqual(kit.fits.fit(window: 8_192).system, small.system, "a window between two built ones takes the smaller")
        func listing(_ fit: TurnFit) async throws -> Int {
            let tool = try XCTUnwrap(fit.tools.first { $0.name == "find_tools" } as? FindToolsTool)
            return try await tool.call(arguments: FindToolsArguments(GeneratedContent(json: #"{"query":"","offset":0}"#))).count
        }
        let large = try await listing(cloud), tight = try await listing(small)
        XCTAssertGreaterThan(large, tight)
        XCTAssertLessThan(tight, 1_500)
    }

    func testAClaudeHopGetsNoEnforcementTextAndAnotherModelDoes() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertFalse(SystemPrompt.enforcesToolUse(provider: "anthropic", model: "claude-sonnet-5-5"))
        XCTAssertTrue(SystemPrompt.enforcesToolUse(provider: "openai", model: "gpt-5") && SystemPrompt.enforcesToolUse(provider: "apple-local", model: AppleSystemModel.identifier))
        let local = DeferredBackend(contextSize: 8_192) { LocalBackend.apple }
        let kit = await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), windows: [200_000, 200_000, 8_192], enforces: [false, true, true], messages: [.user("hi")], turnContext: "", userWords: "hi", taskID: nil)
        defer { kit.computer.finish() }
        let claude = kit.fits.fit(window: 200_000, enforces: false), other = kit.fits.fit(window: 200_000, enforces: true)
        XCTAssertEqual(kit.request.system, claude.system, "the first target decides the request's prompt")
        XCTAssertTrue(other.system.hasPrefix(SystemPrompt.text(contextTokens: 200_000, customInstructions: "", enforcesToolUse: true)))
        XCTAssertFalse(claude.system.hasPrefix(SystemPrompt.text(contextTokens: 200_000, customInstructions: "", enforcesToolUse: true)))
        XCTAssertNotEqual(claude.system, other.system)
        XCTAssertEqual(try listing(claude.tools), try listing(other.tools), "the tools do not depend on the family")
        XCTAssertEqual(kit.fits.adapt(window: 200_000, enforces: true, request: kit.request).system, other.system)
        XCTAssertEqual(kit.fits.adapt(window: 8_192, enforces: true, request: kit.request).system, kit.fits.fit(window: 8_192).system)
        XCTAssertEqual(kit.fits.fit(window: 8_192, enforces: false).system, kit.fits.fit(window: 8_192).system, "a family with no fit of its own at that window takes the smaller one it has")
    }

    func testWaitUntilIsSizedLikeAnyToolAndOnlyOfferedToATaskThatCanWait() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        func kit(window: Int, taskID: TaskID?) async -> TurnKit {
            let local = DeferredBackend(contextSize: window) { LocalBackend.apple }
            return await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("hi")], turnContext: "", userWords: "hi", taskID: taskID, waits: core.waitStore)
        }
        let large = await kit(window: 200_000, taskID: "t_wait"), small = await kit(window: 2_048, taskID: "t_wait"), none = await kit(window: 200_000, taskID: nil)
        XCTAssertTrue(large.tools.map(\.name).contains("wait_until"))
        XCTAssertFalse(small.tools.map(\.name).contains("wait_until"), "a small window defers it")
        XCTAssertTrue(bridge(small).contains("wait_until"), "and still names it for find_tools")
        XCTAssertFalse(none.tools.map(\.name).contains("wait_until"), "a turn with no task has nothing to park")
    }

    func testTheToolListDependsOnTheWindowAndNeverOnTheMessageOrTheConversation() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let earlier = NeutralMessage(role: .assistant, content: [.tool(ToolStep(id: "1", name: "computer", argument: "apps", status: .done, result: "ok"))])
        let chats: [(words: String, messages: [NeutralMessage])] = [
            ("hey", [.user("hey")]), ("what is on my calendar", [.user("what is on my calendar")]), ("click the save button", [.user("click the save button")]),
            ("yes do that", [.user("click the Notes window"), earlier, .user("yes do that")]), ("remind me to call Sam in an hour", [.user("remind me to call Sam in an hour")]), ("turn off the setting", [.user("turn off the setting")])
        ]
        for window in [4_096, 8_192, 16_384, 32_768, 200_000] {
            let local = DeferredBackend(contextSize: window) { LocalBackend.apple }
            var lists: Set<String> = [], systems: Set<String> = []
            for chat in chats {
                let kit = await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: chat.messages, turnContext: "", userWords: chat.words, taskID: nil, waits: core.waitStore)
                lists.insert(try listing(kit)); systems.insert(kit.request.system)
                kit.computer.finish()
            }
            XCTAssertEqual(lists.count, 1, "the tool list changed with the message @ \(window)")
            XCTAssertEqual(systems.count, 1, "the system text changed with the message @ \(window)")
        }
    }

    func testTheComputerToolsAreDirectOnlyWhereTheWindowPaysForThemAndNamedBehindFindToolsBelow() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        func kit(_ words: String, window: Int) async -> TurnKit {
            await core.turnKit(source: .notch, local: DeferredBackend(contextSize: window) { LocalBackend.apple }, localSeesImages: false, model: ModelArgument("local"), messages: [.user(words)], turnContext: "", userWords: words, taskID: nil)
        }
        let small = await kit("click the save button", window: 8_192), large = await kit("hey", window: 200_000)
        XCTAssertFalse(small.tools.map(\.name).contains("computer"), "8K cannot pay for it, whatever the message says")
        XCTAssertTrue(bridge(small).contains("computer") && bridge(small).contains("screen_context") && small.tools.map(\.name).contains("use_tool"), "still named, so it can be called")
        XCTAssertFalse(small.request.system.contains("screen_context"), "a screen tool named in the prompt invites a call on turns about something else")
        XCTAssertTrue(["computer", "screen_context", "desktop_worker", "board"].allSatisfy(large.tools.map(\.name).contains), "a large window lists them on the first message")
        small.computer.finish(); large.computer.finish()
    }

    private func turn(_ words: String, window: Int = 8_192) async throws -> (kit: TurnKit, root: URL) {
        let (core, root) = try makeCore()
        await core.refreshSkills()
        let local = DeferredBackend(contextSize: window) { LocalBackend.apple }
        let kit = await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user(words)], turnContext: "Now: noon.\nApp used before Rick, bundleID (JSON): \"com.apple.dt.Xcode\"",
                                     userWords: words, taskID: nil)
        return (kit, root)
    }

    /// The words and windows both suites build, with the digest each must give. PromptSurfaceTests renders the same turns in full.
    static let fingerprintScenarios: [(words: String, window: Int, expected: String)] = [
        ("hey", 4_096, "update_plan,keep,files,system,find_tools,use_tool 22370fda0515"),
        ("what's on my calendar tomorrow", 4_096, "update_plan,keep,files,system,find_tools,use_tool edb7c44c74df"),
        ("what's on my screen?", 16_384, "update_plan,resolve,keep,files,system,web,calendar,memory,contacts,brief,notify,messages,shell,screen_context,find_tools,use_tool f359e4567282"),
        ("what's on my calendar tomorrow", 8_192, "update_plan,keep,files,system,web,calendar,contacts,find_tools,use_tool 98cbee529d24"),
        ("open Safari", 8_192, "update_plan,keep,files,system,web,calendar,contacts,find_tools,use_tool 9928e4e7d437"),
        ("what's on my calendar tomorrow", 16_384, "update_plan,resolve,keep,files,system,web,calendar,memory,contacts,brief,notify,messages,shell,screen_context,find_tools,use_tool 920222c6633f"),
        ("hey", 16_384, "update_plan,resolve,keep,files,system,web,calendar,memory,contacts,brief,notify,messages,shell,screen_context,find_tools,use_tool b7e0508a2376"),
        ("hey", 200_000, "update_plan,resolve,keep,files,system,web,calendar,memory,contacts,brief,notify,messages,mail,shell,computer,screen_context,desktop_worker,apps,app,browse,clipboard,shortcuts,reminders,settings,models,connections,memory_edit,board,walkthrough,card,automation,read_skill,find_mcp_tools,call_mcp_tool,verify_task,window_dom,verify_window_dom,find_tools a0dd94592747"),
        ("what's on my screen?", 200_000, "update_plan,resolve,keep,files,system,web,calendar,memory,contacts,brief,notify,messages,mail,shell,computer,screen_context,desktop_worker,apps,app,browse,clipboard,shortcuts,reminders,settings,models,connections,memory_edit,board,walkthrough,card,automation,read_skill,find_mcp_tools,call_mcp_tool,verify_task,window_dom,verify_window_dom,find_tools 17990e36d516")
    ]

    /// The kit for one scenario and the turn context it sends, minus what the probes on this Mac add, which the suite has none of.
    static func fingerprintTurn(_ scenario: (words: String, window: Int, expected: String), core: RickCore) async -> (kit: TurnKit, sent: String) {
        let hint = "App used before Rick, bundleID (JSON): \"com.apple.dt.Xcode\"\nThis is only the app's identity, not a screen observation or permission to act."
        let local = DeferredBackend(contextSize: scenario.window) { LocalBackend.apple }
        let context = "Now: Mon 2026-11-02 10:05 America/Los_Angeles." + (TurnIntent.classify(scenario.words) == .desktop ? "\n" + hint : "")
        let kit = await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user(scenario.words)], turnContext: context, userWords: scenario.words, taskID: nil)
        // What the probes find on this Mac can add a "Not working right now" line to the context; the suite has no probes.
        let sent = kit.request.turnContext.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("Not working right now") }.joined(separator: "\n")
        return (kit, sent)
    }

    /// Packages/RickKit/Tests/RModelsTests/BehaviorTests.swift builds the same turns for real models and holds these strings too.
    func testTurnKitMatchesTheBehaviorSuiteMirror() async throws {
        let (core, root) = try Self.makeCore(appMapDefaults: [])
        defer { try? FileManager.default.removeItem(at: root) }
        await core.refreshSkills()
        for scenario in Self.fingerprintScenarios {
            let (kit, sent) = await Self.fingerprintTurn(scenario, core: core)
            let digest = SHA256.hash(data: Data((kit.request.system + "\u{0}" + sent).utf8)).map { String(format: "%02x", $0) }.joined().prefix(12)
            XCTAssertEqual("\(kit.tools.map(\.name).joined(separator: ",")) \(digest)", scenario.expected, "\(scenario.words) @ \(scenario.window)")
            XCTAssertFalse(kit.request.system.contains("Not working right now"), "what probes find changes between turns, so it rides the context and the cached prompt holds")
        }
    }

    func testTheGlanceIsTheLastImageAndTheContextSaysItIsRicksOwnView() {
        let attached = ImageSource(mediaType: "image/png", base64Data: "AA", name: "photo.png"), glance = ImageSource(mediaType: "image/jpeg", base64Data: "BB")
        let request = ModelRequest(system: "s", messages: [.user("hi"), NeutralMessage(role: .user, content: [.text("what is this"), .image(attached)])], turnContext: "Now: Mon.")
        let sent = RickCore.attaching(glance, to: request)
        XCTAssertEqual(sent.messages.last?.content.last, .image(glance))
        XCTAssertTrue(sent.messages.last?.content.contains(.image(attached)) == true, "the user's own attachment stays")
        XCTAssertEqual(sent.messages.first, request.messages.first)
        XCTAssertEqual(sent.turnContext, "Now: Mon.\n" + RickCore.glanceNote)
        XCTAssertTrue(RickCore.glanceNote.contains("silently") && RickCore.glanceNote.contains("never describe it unasked"))
        XCTAssertEqual(RickCore.attaching(glance, to: ModelRequest(system: "s", messages: [.user("hi")])).turnContext, RickCore.glanceNote, "no leading newline when the context was empty")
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
            XCTAssertFalse(kit.tools.map(\.name).contains("screen_context"), "the 8K window defers the screen tool")
        }
    }

    func testThePromptIsTheSameForEveryKindOfTurnAndOnlyTheContextChanges() async throws {
        let (hey, rootA) = try await turn("hey"), (calendar, rootB) = try await turn("what meetings do I have tomorrow?"), (_, rootC) = try await turn("what's on my screen?")
        defer { for root in [rootA, rootB, rootC] { try? FileManager.default.removeItem(at: root) } }
        XCTAssertEqual(hey.request.system, calendar.request.system)
        XCTAssertEqual(try listing(hey), try listing(calendar))
        XCTAssertFalse(calendar.request.turnContext.contains(String(DesktopWorkflows.guidance.prefix(80))))
        XCTAssertEqual(Set(hey.tools.map(\.name)).intersection(["files", "web", "calendar", "reminders"]), ["files", "web", "calendar"], "the same core tools are direct every turn, and reminders wait behind find_tools")
    }

    func testTheSkillIndexIsSortedTheSameBytesForAnyWordsAndSitsBeforeTheMemoryBlock() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        await core.refreshSkills()
        let memory = "\nWhat I remember: the user's boat is Marigold."
        func system(_ words: String, window: Int) async -> String {
            let local = DeferredBackend(contextSize: window) { LocalBackend.apple }
            return await core.turnKit(source: .notch, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user(words)], turnContext: "", userWords: words, taskID: nil, memory: memory).request.system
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
            XCTAssertTrue(kit.request.turnContext.contains(String(DesktopWorkflows.guidance(contextTokens: 8_192).prefix(80))), words)
            XCTAssertTrue(kit.request.turnContext.contains("screen_context"), words)
            XCTAssertTrue(kit.request.turnContext.contains("com.apple.dt.Xcode"), words)
            XCTAssertTrue(bridge(kit).contains("screen_context"), words)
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

    func testUseToolRunsADeferredToolByNameAndALargeWindowListsTheScreenToolsFromTheFirstMessage() async throws {
        func run<T: Tool>(_ tool: T, _ json: String) async throws -> String { String(describing: try await tool.call(arguments: T.Arguments(GeneratedContent(json: json)))) }
        let (kit, root) = try await turn("hey", window: 2_048)
        defer { try? FileManager.default.removeItem(at: root) }
        let use = try XCTUnwrap(kit.tools.first { $0.name == "use_tool" })
        _ = try await run(use, #"{"tool":"clipboard","argumentsJSON":"{\"action\":\"read\"}"}"#)
        do { _ = try await run(use, #"{"tool":"clipbord","argumentsJSON":"{}"}"#); XCTFail("ran a tool nothing has") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Closest tools") && error.localizedDescription.contains("clipboard")) }

        let (greeting, greetingRoot) = try await turn("hey", window: 200_000)
        defer { try? FileManager.default.removeItem(at: greetingRoot) }
        XCTAssertTrue(greeting.tools.map(\.name).contains("screen_context"), "a large window lists the screen tools from the first message, so the list never changes")
    }

    func testScheduleIsListedOrNamedTheSameWhateverTheMessageSays() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-kit-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        core.screenHint = { "" }
        func turn(_ words: String, window: Int) async -> TurnKit {
            await core.turnKit(source: .notch, local: DeferredBackend(contextSize: window) { LocalBackend.apple }, localSeesImages: false, model: ModelArgument("local"), messages: [.user(words)], turnContext: "",
                               userWords: words, taskID: nil, waits: core.waitStore)
        }
        for window in [8_192, 16_384] {
            let chat = await turn("hey", window: window), later = await turn("remind me to call Sam in an hour", window: window)
            XCTAssertEqual(chat.tools.map(\.name), later.tools.map(\.name), "@ \(window)")
            XCTAssertTrue(chat.tools.map(\.name).contains("schedule") || bridge(chat).contains("schedule"), "reachable @ \(window)")
        }
        let eager = await turn("hey", window: 16_384)
        XCTAssertTrue(eager.tools.map(\.name).contains("schedule"), "the 16K window pays for it")
    }

    func testAJobsPinnedGoalEndsThePromptOfEveryWindowAndSurvivesAdapt() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let goal = "Pinned goal: finish the quarterly report by Friday."
        let local = DeferredBackend(contextSize: 2_048) { LocalBackend.apple }
        let kit = await core.turnKit(source: .task, local: local, localSeesImages: false, model: ModelArgument("local"), windows: [200_000, 8_192, 2_048], messages: [.user("continue")], turnContext: "", userWords: "continue",
                                     taskID: "t_job", pinned: goal)
        XCTAssertTrue(kit.request.system.hasSuffix(goal))
        for window in [200_000, 16_384, 8_192, 4_096, 2_048, 1_024] {
            XCTAssertTrue(kit.fits.adapt(window: window, request: kit.request).system.hasSuffix(goal), "window \(window)")
        }
        let bare = await core.turnKit(source: .task, local: local, localSeesImages: false, model: ModelArgument("local"), windows: [8_192], messages: [.user("continue")], turnContext: "", userWords: "continue", taskID: "t_job")
        XCTAssertFalse(bare.request.system.contains(goal))
    }

    func testOnlyAnAppGetsTheLaunchNoteAndARoutinesWordsCountToo() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = DeferredBackend(contextSize: 8_192) { LocalBackend.apple }
        func context(_ words: String, source: TurnSource = .notch, intentWords: String? = nil) async -> String {
            await core.turnKit(source: source, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user(words)], turnContext: "", userWords: words, intentWords: intentWords, taskID: source == .routine ? "t_r" : nil).request.turnContext
        }
        for words in ["start a timer", "open my calendar", "quit smoking"] {
            let text = await context(words)
            XCTAssertFalse(text.contains(TurnIntent.appNote), words)
        }
        let safari = await context("open Safari")
        XCTAssertTrue(safari.contains(TurnIntent.appNote))
        let routine = await context("Run the routine.", source: .routine, intentWords: "open Safari")
        XCTAssertTrue(routine.contains(TurnIntent.appNote), "a routine's described work picks its notes like its tools")
    }

    private func largeKit(_ core: RickCore, window: Int, messages: [NeutralMessage], words: String, skill: RickSkill? = nil, plan: SkillMCPPlan? = nil) async -> TurnKit {
        await core.turnKit(source: .notch, local: DeferredBackend(contextSize: window) { LocalBackend.apple }, localSeesImages: false, model: ModelArgument("local"), windows: [window], messages: messages, turnContext: "Now: noon.", userWords: words,
                           taskID: nil, readOnly: DesktopRequestPolicy.requiresReadOnly(words), waits: core.waitStore, skill: skill, plan: plan)
    }

    private func listing(_ kit: TurnKit) throws -> String { try listing(kit.tools) }

    private func listing(_ tools: [any Tool]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try tools.map { [$0.name, $0.description, String(decoding: try encoder.encode($0.parameters), as: UTF8.self)].joined(separator: "|") }.joined(separator: "\n")
    }

    /// The model's prompt cache is keyed on the tool list and the system text, so from `SystemPrompt.largeFrom` up neither may change with the message.
    func testALargeWindowSendsTheSameToolsAndPromptOnEveryTurnWhateverTheMessage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-kit-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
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
            if window >= 100_000 { XCTAssertTrue(Set(names[0].split(separator: ",").map(String.init)).isSuperset(of: ["computer", "screen_context", "desktop_worker", "board", "schedule"]), "@ \(window): \(names[0])") }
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

    private func warmableCore() throws -> (RickCore, URL) {
        let (core, root) = try makeCore()
        core.refreshModelStatus()
        return (core, root)
    }

    /// The spans that end while `work` runs.
    private func spans(during work: () async -> Void) async -> [String] {
        let seen = OSAllocatedUnfairLock(initialState: [String]())
        Perf.observe { name, _ in seen.withLock { $0.append(name) } }
        await work()
        Perf.observe(nil)
        return seen.withLock { $0 }
    }

    func testPanelOpensBuildTheOnDeviceWarmUpOnceUntilSomethingItIsBuiltFromChanges() async throws {
        let (core, root) = try warmableCore()
        defer { try? FileManager.default.removeItem(at: root) }
        try XCTSkipUnless(core.canChat, "the on-device model is not available in this run")
        await core.prewarmSession { true }?.value
        try XCTSkipUnless(FoundationChatModel.holdsParkedSession, "the system refused the warm-up")
        for _ in 0..<5 { await core.prewarmSession { true }?.value }
        XCTAssertEqual(core.sessionWarmBuilds, 1, "six opens warm once")
        try core.settingsFile.update { $0.customInstructions = "Answer in one line." }
        await core.prewarmSession { true }?.value
        XCTAssertEqual(core.sessionWarmBuilds, 2, "a changed setting is a new warm-up")
        await core.prewarmSession { true }?.value
        XCTAssertEqual(core.sessionWarmBuilds, 2)
    }

    func testTheFirstTurnAfterTheWarmUpTakesTheParkedSession() async throws {
        let (core, root) = try warmableCore()
        defer { try? FileManager.default.removeItem(at: root) }
        try XCTSkipUnless(core.canChat, "the on-device model is not available in this run")
        await core.prewarmSession { true }?.value
        try XCTSkipUnless(FoundationChatModel.holdsParkedSession, "the system refused the warm-up")
        let local = core.deferredModel()
        let words = "what is on my calendar tomorrow"
        let kit = await core.turnKit(source: .notch, local: local.backend, localSeesImages: local.seesImages, messages: [.user("hi"), .user(words)], turnContext: "Now: noon.", userWords: words, taskID: "t_typed", waits: core.waitStore)
        defer { kit.computer.finish() }
        let tools = RecoveringTools.wrap(kit.fits.fit(window: local.backend.contextSize).tools)
        XCTAssertTrue(FoundationChatModel.holdsParkedSession(for: tools), "a typed turn lists the tools, `find_tools` text included, that the warm-up parked")
    }

    func testTheWarmUpReadsNoneOfWhatATurnGathers() async throws {
        let (core, root) = try warmableCore()
        defer { try? FileManager.default.removeItem(at: root) }
        try XCTSkipUnless(core.canChat, "the on-device model is not available in this run")
        let ended = await spans { await core.prewarmSession { true }?.value }
        XCTAssertEqual(core.sessionWarmBuilds, 1)
        XCTAssertFalse(ended.contains(Perf.Span.turnGather.name.description), "memory, probes, apps and servers are what a turn waits on, not what a warm-up needs")
        XCTAssertFalse(ended.contains(Perf.Span.turnRecall.name.description))
    }

    func testTheWarmUpStartsOnlyAfterThePanelSettlesAndOnlyWhileItIsOpen() async throws {
        let (core, root) = try warmableCore()
        defer { try? FileManager.default.removeItem(at: root) }
        try XCTSkipUnless(core.canChat, "the on-device model is not available in this run")
        var builtBeforeSettling: Int?
        await core.prewarmSession { try? await Task.sleep(for: .milliseconds(50)); builtBeforeSettling = core.sessionWarmBuilds; return false }?.value
        XCTAssertEqual(builtBeforeSettling, 0)
        XCTAssertEqual(core.sessionWarmBuilds, 0, "a panel that closed before it settled warms nothing")
        await core.prewarmSession { true }?.value
        XCTAssertEqual(core.sessionWarmBuilds, 1)
    }

    func testNoWarmUpWhileTheSystemIsShortOfMemory() async throws {
        let (core, root) = try Self.makeCore(onDeviceGate: OnDeviceGate(underPressure: { true }))
        defer { try? FileManager.default.removeItem(at: root) }
        core.refreshModelStatus()
        try XCTSkipUnless(core.canChat, "the on-device model is not available in this run")
        XCTAssertNil(core.prewarmSession { true })
        XCTAssertEqual(core.sessionWarmBuilds, 0)
    }

    func testARouteThatStartsInTheCloudWarmsNothingOnThisMac() async throws {
        let (core, root) = try warmableCore()
        defer { try? FileManager.default.removeItem(at: root) }
        try XCTSkipUnless(core.canChat, "the on-device model is not available in this run")
        try core.setBaseURL("http://localhost:11434/v1", for: .custom)
        try core.setCloudModel("llama3", for: .custom)
        try core.setConsent(.custom, granted: true)
        try core.setModelChain([ChainEntry(route: .cloud(.custom))])
        let local = core.deferredModel()
        XCTAssertFalse(core.startsOnDevice(.init(tokens: 0, images: false), local: local.backend, localSeesImages: local.seesImages), "premise: the first message goes to the cloud")
        XCTAssertNil(core.prewarmSession { true })
        XCTAssertEqual(core.sessionWarmBuilds, 0)
        try core.setModelChain([ChainEntry(route: .cloud(.custom)), ChainEntry(route: .local)])
        XCTAssertNil(core.prewarmSession { true }, "This Mac behind a working cloud target is only a fallback")
    }
}
