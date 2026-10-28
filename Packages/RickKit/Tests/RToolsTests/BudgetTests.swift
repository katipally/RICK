import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RTools

/// Tool definitions ride in every request, so their size comes straight out of a 16K context.
@MainActor
struct SchemaBudgetTests {
    static let charBudget = 7_000
    static let appleTokenBudget = 1_900
    static let fullSetTokenBudget = 3_100
    static let tightSetTokenBudget = 2_600

    func definition(_ tool: any Tool) -> String {
        let schema = (try? JSONEncoder().encode(tool.parameters)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return tool.name + tool.description + schema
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

    @Test func schemaCharactersStayUnderBudget() {
        let h = Harness()
        defer { h.cleanUp() }
        let sizes = h.tools.map { ($0.name, definition($0).count) }
        let total = sizes.reduce(0) { $0 + $1.1 }
        print("TOOL SCHEMA CHARS", sizes.map { "\($0.0)=\($0.1)" }.joined(separator: " "), "total=\(total)")
        #expect(total < Self.charBudget)
    }

    @Test(.enabled(if: SystemLanguageModel.default.availability == .available))
    func appleTokenCountStaysUnderBudget() async throws {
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
    @Test(.enabled(if: SystemLanguageModel.default.availability == .available))
    func fullPerTurnToolSetLeavesRoomInTheAppleContext() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let model = SystemLanguageModel.default
        let extras: [any Tool] = ComputerTurn(backend: .apple, approver: h.approver, trace: h.trace, instructions: "", maxTokens: 512, stop: {}).tools
            + [SkillReadTool(library: SkillLibrary(directory: h.root), enabled: ["skill"]),
               MCPFindTool(registry: MCPRegistry(), budget: MCPCallBudget()),
               MCPCallTool(registry: MCPRegistry(), budget: MCPCallBudget(), approve: { _ in true })]
        let tight = RickTools.make(h.system, approver: h.approver, trace: h.trace, omitting: RickTools.tightContextOmitted)
        let full = try await model.tokenCount(for: h.tools + extras)
        let reduced = try await model.tokenCount(for: tight + extras)
        let builtIns = try await model.tokenCount(for: h.tools)
        print("PER-TURN TOOL TOKENS (Apple) builtIns=\(builtIns) full=\(full) tight=\(reduced) extras=\(try await model.tokenCount(for: extras)) context=\(model.contextSize)")
        #expect(full < Self.fullSetTokenBudget)
        #expect(reduced < full)
        #expect(reduced < Self.tightSetTokenBudget)
    }
}
