import Foundation
import FoundationModels
import RComputer
import RMCP
import Testing
@testable import RChat
@testable import RTools

/// The model can report itself available and still refuse to count tokens (ModelManager error 1013), so these tests ask it to count something first and skip when it cannot.
private func skipUnlessAppleModelCountsTokens() async throws {
    let model = SystemLanguageModel.default
    if model.availability != .available { try Test.cancel("The Apple on-device model is unavailable") }
    do { _ = try await model.tokenCount(for: Prompt("probe")) } catch { try Test.cancel("The Apple on-device model cannot count tokens here: \(error.localizedDescription)") }
}

/// Tool definitions ride in every request, so their size comes straight out of a 16K context.
@MainActor
struct SchemaBudgetTests {
    static let charBudget = 7_000
    static let appleTokenBudget = 1_900
    static let fullSetTokenBudget = 3_381

    func definition(_ tool: any Tool) -> String {
        let schema = (try? JSONEncoder().encode(tool.parameters)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return tool.name + tool.description + schema
    }

    /// What a chat turn adds, and the one tool a background turn adds, so both count against the window.
    static func delegation(_ h: Harness) -> [any Tool] {
        struct Idle: TaskDelegating {
            var running: Set<TaskID> { [] }
            func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary { BackgroundSummary(id: "t", title: "", status: .running) }
            func list() async -> [BackgroundSummary] { [] }
            func summary(_ id: TaskID) async -> BackgroundSummary? { nil }
            func steer(_ id: TaskID, _ text: String) async throws {}
            func stop(_ id: TaskID) async throws {}
        }
        return [StartTaskTool(delegate: Idle(), approver: h.approver, trace: h.trace, messages: [], userWords: "", taskID: nil, caller: "chat"),
                TasksTool(delegate: Idle(), approver: h.approver, trace: h.trace, taskID: nil, caller: "chat")]
    }

    @Test func twelveToolsOneDomainEach() {
        let h = Harness()
        defer { h.cleanUp() }
        #expect(h.tools.map(\.name) == ["calendar", "reminders", "contacts", "files", "shell", "web", "clipboard", "notify", "apps", "shortcuts", "mail", "messages"])
    }

    @Test func definitionsAreShortAndImperative() {
        let h = Harness()
        defer { h.cleanUp() }
        for tool in h.tools {
            #expect(tool.description.count <= 130, "\(tool.name) description is \(tool.description.count) characters")
            #expect(!tool.description.contains("\u{2014}"))
        }
    }

    @Test func delegationDefinitionsAreShortAndImperative() {
        let h = Harness()
        defer { h.cleanUp() }
        let box = QuestionBox()
        for tool in Self.delegation(h) + [AskUserTool(box: box, approver: h.approver, trace: h.trace, taskID: nil, caller: "task")] {
            #expect(tool.description.count <= 130, "\(tool.name) description is \(tool.description.count) characters")
            #expect(!tool.description.contains("\u{2014}"))
        }
    }

    @Test func schemaCharactersStayUnderBudget() {
        let h = Harness()
        defer { h.cleanUp() }
        let sizes = h.tools.map { ($0.name, definition($0).count) }
        let total = sizes.reduce(0) { $0 + $1.1 }
        print("TOOL SCHEMA CHARS", sizes.map { "\($0.0)=\($0.1)" }.joined(separator: " "), "total=\(total)")
        #expect(total < Self.charBudget)
    }

    @Test
    func appleTokenCountStaysUnderBudget() async throws {
        try await skipUnlessAppleModelCountsTokens()
        let h = Harness()
        defer { h.cleanUp() }
        let tools = h.tools
        let total = try await SystemLanguageModel.default.tokenCount(for: tools)
        var parts: [String] = []
        for tool in tools { parts.append("\(tool.name)=\(try await SystemLanguageModel.default.tokenCount(for: [tool]))") }
        print("TOOL SCHEMA TOKENS (Apple)", parts.joined(separator: " "), "total=\(total)")
        #expect(total < Self.appleTokenBudget)
    }

    /// Everything a turn sends to the Apple model: built-ins, computer tools, read_skill and the MCP meta-tools.
    @Test
    func fullPerTurnToolSetLeavesRoomInTheAppleContext() async throws {
        try await skipUnlessAppleModelCountsTokens()
        let h = Harness()
        defer { h.cleanUp() }
        let model = SystemLanguageModel.default
        let extras: [any Tool] = ComputerTurn(backend: .apple, approver: h.approver, trace: h.trace, instructions: "", maxTokens: 512, stop: {}).tools
            + [SkillReadTool(library: SkillLibrary(directory: h.root), enabled: ["skill"]),
               MCPFindTool(registry: MCPRegistry(), budget: MCPCallBudget()),
               MCPCallTool(registry: MCPRegistry(), budget: MCPCallBudget(), approve: { _ in true })]
            + Self.delegation(h)
        let full = try await model.tokenCount(for: h.tools + extras)
        let builtIns = try await model.tokenCount(for: h.tools)
        print("PER-TURN TOOL TOKENS (Apple) builtIns=\(builtIns) full=\(full) extras=\(try await model.tokenCount(for: extras)) delegation=\(try await model.tokenCount(for: Self.delegation(h))) context=\(model.contextSize)")
        #expect(full < Self.fullSetTokenBudget)
    }
}
