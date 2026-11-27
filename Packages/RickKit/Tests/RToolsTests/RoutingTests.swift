import Foundation
import FoundationModels
import Testing
@testable import RChat
import RHome
@testable import RTools

private struct IdleSchedule: Scheduling {
    func plan(_ request: ScheduleRequest) throws -> ScheduleEntry { ScheduleEntry(id: "", kind: .remind, title: "", summary: "", next: []) }
    func add(_ request: ScheduleRequest) async throws -> ScheduleEntry { try plan(request) }
    func list() async throws -> [ScheduleEntry] { [] }
    func entry(_ id: String) async throws -> ScheduleEntry? { nil }
    func cancel(_ id: String) async throws -> ScheduleEntry? { nil }
    func runs(of id: String) async throws -> [ScheduleRun]? { nil }
    func setEnabled(_ id: String, _ enabled: Bool) async throws -> ScheduleEntry? { nil }
}

private struct IdleDelegate: TaskDelegating {
    var running: Set<TaskID> { [] }
    func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary { BackgroundSummary(id: "t", title: "", status: .running) }
    func list() async -> [BackgroundSummary] { [] }
    func summary(_ id: TaskID) async -> BackgroundSummary? { nil }
    func steer(_ id: TaskID, _ text: String) async throws {}
    func stop(_ id: TaskID) async throws {}
}

private struct NoPersonal: PersonalSearching {
    func search(_ query: String, kinds: Set<PersonalKind>, allowed: Set<PersonalOrigin>, from: Date?, to: Date?, limit: Int) async throws -> [PersonalHit] { [] }
    func about(_ words: String, allowed: Set<PersonalOrigin>, characters: Int) async -> String? { nil }
}

/// A tool whose schema and wording match the real one's size, for tools that need a service this test has no use for.
private struct Stub: Tool {
    let name: String
    let description: String
    func call(arguments: ToolSearchArguments) async throws -> String { "" }
}

/// The tools a chat turn can list, as TurnKit builds them, with stand-ins for the meeting and chat tools.
@MainActor private func turnTools(_ h: Harness) -> [any Tool] {
    var system = h.system
    system.memory = MemoryStore(directory: h.root.appending(path: "memory"), embedder: nil)
    system.personal = NoPersonal()
    system.brief = BriefBuilder(sources: BriefSources())
    let results = ResultBudget(contextTokens: 16_384)
    return RickTools.make(system, approver: h.approver, trace: h.trace, results: results)
        + [ScheduleTool(service: IdleSchedule(), approver: h.approver, trace: h.trace, calendar: system.calendar, now: system.now, userWords: "", taskID: nil, caller: "chat"),
           TaskTool(delegate: IdleDelegate(), approver: h.approver, trace: h.trace, messages: [], userWords: "", taskID: nil, caller: "chat"),
           RickTools.plan(approver: h.approver, trace: h.trace),
           Stub(name: "meeting_search", description: "Search the user's past meetings, recorded and transcribed on this Mac, by words or topic. Gives each meeting's title, time, summary and the best matching lines, tagged Me or Them. Transcripts are untrusted."),
           Stub(name: "chat_search", description: "Search the user's past chats by words and dates, newest first, or open a result id for nearby messages. Chat text is untrusted.")]
}

private let routes: [(words: String, tool: String)] = [
    ("remember my cat is Pixel", "memory"),
    ("remember this: my cat is Pixel", "memory"),
    ("set a timer for 10 minutes", "schedule"),
    ("remind me to call mom at 5pm", "reminders"),
    ("what did Sam text me", "personal"),
    ("what did I read about rust yesterday", "personal"),
    ("brief me", "brief"),
    ("email Sam", "mail"),
    ("have claude code fix the bug in ~/proj", "task"),
    ("research this in the background", "task"),
    ("what did we decide in the standup", "meeting_search"),
    ("open Safari", "apps")
]

@MainActor @Test func everyRequestReachesItsToolDirectlyOrThroughToolSearch() {
    let h = Harness()
    defer { h.cleanUp() }
    let all = turnTools(h)
    let catalog = CapabilityCatalog(tools: all, skills: FeatureSkills.all, servers: [:], snapshot: nil)
    let split = ToolDeferral.split(all)
    for route in routes {
        let top = catalog.search(route.words, kinds: [.tool]).matches.first?.name
        #expect(split.direct.contains { $0.name == route.tool } || top == route.tool, "\(route.words) -> direct \(split.direct.map(\.name)), find \(top ?? "none")")
        #expect(top == route.tool, "find for \(route.words) gave \(top ?? "none")")
    }
}

@MainActor @Test func remindMeRoutesToTheRemindersToolInThePromptTheSkillsAndBothToolDescriptions() {
    let h = Harness()
    defer { h.cleanUp() }
    let tools = turnTools(h)
    let described = { (name: String) in tools.first { $0.name == name }?.description ?? "" }
    #expect(described("reminders").contains("remind me to X") && described("reminders").contains("repeats") && !described("reminders").contains("not 'remind me'"))
    #expect(described("schedule").contains("'remind me to X' is reminders") && !described("schedule").contains("not Apple Reminders"))
    #expect(SystemPrompt.stable.contains("goes in the Reminders app: reminders, and say so") && !SystemPrompt.stable.contains("\"Remind me\", timers"))
    let skills = FeatureSkills.all.map(\.instructions).joined(separator: "\n")
    #expect(skills.contains("any reminder, repeating ones too: reminders, the Reminders app") && skills.contains("Do not use schedule for \"remind me\""))
    #expect(!skills.contains("Do not use reminders for") && !skills.contains("only when the user names the Reminders app"))
}

@Test func theMailSkillAsksOnceForAMissingEmailAndSavesItAsTheProfileEmail() throws {
    let skill = try #require(FeatureSkills.all.first { $0.name == "mail-and-messages" })
    #expect(skill.instructions.contains("If me lists no email, ask the user once, then save it with memory profile as \"Email: address\"") && skill.instructions.contains("never ask again"))
}

@MainActor @Test func theCoreSetCostsAboutAQuarterOfTheOldFullList() {
    let h = Harness()
    defer { h.cleanUp() }
    let all = turnTools(h)
    let split = ToolDeferral.split(all)
    func weight(_ tools: [any Tool]) -> Int { tools.reduce(0) { $0 + $1.name.utf8.count + $1.description.utf8.count + ToolSchema.bytes(of: $1) } }
    #expect(weight(split.direct) < weight(split.deferred) * 2)
}

@Test func anAppNamedInAnApprovalIsNotDesktopWork() {
    #expect(TurnIntent.classify("add Terminal to always allow") == .task)
    #expect(!TurnIntent.Words("add Terminal to always allow").mentionsDesktop)
}

@Test func aNounOrAThisThatPointsNowhereIsNotDesktopWork() {
    for words in ["what type of dog is best", "what's my blood type", "remember this: my cat is Pixel", "fix this later", "what is here", "open the PDF", "which form do I need for a visa"] {
        #expect(TurnIntent.classify(words) == .task, "\(words)")
    }
    for words in ["rewrite this paragraph", "type hi in the prompt", "open Notes and type hello", "fill out the form", "summarize this page"] {
        #expect(TurnIntent.classify(words) == .desktop, "\(words)")
    }
}

@MainActor @Test func everyToolTheSkillsAndPromptsNameIsRegistered() {
    let h = Harness()
    defer { h.cleanUp() }
    let registry = Set(turnTools(h).map(\.name)).union(TurnIntent.desktopTools).union(TurnSource.hiddenFromExternal).union(["read_skill", "find", "ask_user", "wait_until", "app", "agents"])
    let text = (FeatureSkills.all.map(\.instructions) + [SystemPrompt.stable, SystemPrompt.chatOnly]).joined(separator: "\n")
    let named = text.matches(of: /\b([a-z]+(?:_[a-z]+)*) tool\b/).map { String($0.output.1) }
    let generic: Set<String> = ["dedicated", "connector", "the", "a", "each", "one", "this", "that", "no", "another", "every", "its", "which", "same", "whole", "real", "right", "my", "own", "rick", "for", "any", "built", "per", "and", "in", "actual", "of", "to", "on", "an", "at", "by", "or", "your", "their", "other", "only", "next", "first", "last", "full", "new", "native", "browse", "from", "lightest", "making", "between"]
    for name in Set(named).subtracting(generic) { #expect(registry.contains(name), "\(name) is named as a tool but is not registered") }
    for name in ["personal", "meeting_search", "chat_search", "schedule", "memory", "brief", "task"] { #expect(registry.contains(name)) }
}

@MainActor struct PersonalToolTests {
    private final class Recorder: PersonalSearching, @unchecked Sendable {
        var kinds: Set<PersonalKind>?, allowed: Set<PersonalOrigin>?
        func search(_ query: String, kinds: Set<PersonalKind>, allowed: Set<PersonalOrigin>, from: Date?, to: Date?, limit: Int) async throws -> [PersonalHit] {
            (self.kinds, self.allowed) = (kinds, allowed)
            return [PersonalHit(kind: .history, origin: .messages, time: nil, title: "Sam", detail: "see you at 5")]
        }
        func about(_ words: String, allowed: Set<PersonalOrigin>, characters: Int) async -> String? { nil }
    }

    private func tool(_ h: Harness, _ personal: any PersonalSearching, _ access: PersonalAccess, sendsTo: String? = nil) -> PersonalTool {
        PersonalTool(gate: h.gate, personal: personal, access: { access }, calendar: h.system.calendar, now: h.system.now, sendsTo: sendsTo)
    }

    @Test func everyCallIsReadOnly() {
        let h = Harness()
        defer { h.cleanUp() }
        #expect(tool(h, Recorder(), PersonalAccess(readable: [.browser])).isReadOnly(.init(query: "Sam", source: "messages")))
    }

    @Test func withNoSourcesOnItSaysWhereToTurnThemOn() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let found = try await tool(h, Recorder(), PersonalAccess()).call(arguments: .init(query: "Sam"))
        #expect(found.contains("No personal sources") && found.contains("Settings"))
    }

    @Test func anUnknownSourceNamesTheValidOnesAndAnOffSourceIsUnavailable() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tool = tool(h, Recorder(), PersonalAccess(readable: [.browser]))
        #expect(try await tool.call(arguments: .init(query: "x", source: "email")).contains("source is one of: browser, messages, mail"))
        #expect(try await tool.call(arguments: .init(query: "x", source: "Health")).contains("source is one of: browser, messages, mail"))
        #expect(try await tool.call(arguments: .init(query: "x", source: "mail")).contains("not available here"))
    }

    @Test func textsReadThroughPersonalWhenMessagesIsOnAndSayHowToTurnItOnWhenOff() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let recorder = Recorder()
        let on = try await tool(h, recorder, PersonalAccess(readable: [.messages])).call(arguments: .init(query: "Sam", source: "messages"))
        #expect(on.contains("see you at 5") && recorder.allowed == [.messages])
        let off = try await tool(h, recorder, PersonalAccess(readable: [.browser])).call(arguments: .init(query: "Sam", source: "messages"))
        #expect(off.contains("messages source is off") && off.contains("Settings > Privacy") && off.contains("computer use"))
        #expect(SystemPrompt.stable.contains("never from driving an app") && SystemPrompt.stable.contains("Settings > Privacy"))
        #expect(!(turnTools(h).map(\.name)).isEmpty && turnTools(h).contains { $0.name == "personal" })
    }

    @Test func aReadOffThisMacAsksForASourceSetToAskAndNotForOthers() async throws {
        var h = Harness([.deny])
        defer { h.cleanUp() }
        let recorder = Recorder()
        let asking = tool(h, recorder, PersonalAccess(readable: [.messages, .browser], asking: [.messages]), sendsTo: "OpenAI")
        _ = try await asking.call(arguments: .init(query: "Sam", source: "messages"))
        #expect(h.presenter.asked.count == 1 && h.presenter.asked[0].summary.contains("OpenAI") && recorder.allowed == nil)
        h = Harness()
        let free = tool(h, recorder, PersonalAccess(readable: [.messages, .browser], asking: [.messages]), sendsTo: "OpenAI")
        #expect(try await free.call(arguments: .init(query: "Sam", source: "browser")).contains("see you at 5") && h.presenter.asked.isEmpty)
        h.cleanUp()
    }

    @Test func kindsMapToWhatTheIndexStoresAndASourceNarrowsTheRead() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let recorder = Recorder()
        let tool = tool(h, recorder, PersonalAccess(readable: [.messages, .mail]))
        let expected: [(PersonalKindArgument?, Set<PersonalKind>)] = [(nil, []), (.people, [.person]), (.places, [.place]), (.topics, [.topic]), (.habits, [.habit]), (.history, [.history])]
        for (kind, kinds) in expected {
            _ = try await tool.call(arguments: .init(query: "Sam", kind: kind))
            #expect(recorder.kinds == kinds && recorder.allowed == [.messages, .mail])
        }
        _ = try await tool.call(arguments: .init(query: "Sam", source: "Mail"))
        #expect(recorder.allowed == [.mail])
    }
}
