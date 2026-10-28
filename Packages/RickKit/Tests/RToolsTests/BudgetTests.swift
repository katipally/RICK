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
}
