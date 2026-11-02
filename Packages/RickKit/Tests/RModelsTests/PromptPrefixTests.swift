import Foundation
import MLXLMCommon
import RHome
import RTools
import Testing
@testable import RModels

@Test func promptCacheStaysOnlyWhileItFitsTheReservationAndLeavesHeadroom() {
    let reserved: Int64 = 100 << 20
    let headroom = ModelSelection.headroomBytes
    #expect(PromptCacheBudget.admits(bytes: 100 << 20, reserved: reserved, available: headroom))
    #expect(!PromptCacheBudget.admits(bytes: (100 << 20) + 1, reserved: reserved, available: .max))
    #expect(!PromptCacheBudget.admits(bytes: 1, reserved: reserved, available: headroom - 1))
    #expect(!PromptCacheBudget.admits(bytes: 1, reserved: 0, available: .max))
}

private let gemmaFolder = ModelFolders(root: RickHome.resolved().models).directory(for: ModelCatalog.gemmaE2B)!

private func commonPrefix(_ a: [Int], _ b: [Int]) -> Int { zip(a, b).prefix { $0 == $1 }.count }

/// Renders with the model's real chat template. Needs only its tokenizer files, no weights and no GPU.
@Suite(.enabled(if: FileManager.default.fileExists(atPath: gemmaFolder.appendingPathComponent("chat_template.jinja").path)))
struct StablePromptPrefixTests {
    private static let tools: [[String: any Sendable]] = (1...12).map { index in
        let query: [String: any Sendable] = ["type": "string", "description": "What to look up."]
        let parameters: [String: any Sendable] = ["type": "object", "properties": ["query": query] as [String: any Sendable], "required": ["query"] as [String]]
        let function: [String: any Sendable] = ["name": "lookup_source_\(index)", "description": String(repeating: "Search source \(index) for matching records. ", count: 12), "parameters": parameters]
        return ["type": "function", "function": function]
    }

    private let system = "You are Rick, a helpful AI assistant. Use tools only when the request needs them.\n" + RickTools.capabilityLine

    private func render(_ tokenizer: any MLXLMCommon.Tokenizer, _ messages: [(String, String)], system: String) throws -> [Int] {
        let chat = [["role": "system", "content": system]] + messages.map { ["role": $0.0, "content": $0.1] }
        return try tokenizer.applyChatTemplate(messages: chat as [[String: any Sendable]], tools: Self.tools, additionalContext: nil)
    }

    @Test func onlyTheLatestUserTurnChangesWhenTheClockAndFrontmostAppDo() async throws {
        let tokenizer = try await TransformersTokenizerLoader().load(from: gemmaFolder)
        let history = [("user", "Name a color."), ("assistant", "Blue."), ("user", "Name a fruit of that color.")]
        func prompt(_ context: String) throws -> [Int] { try render(tokenizer, Array(history.dropLast()) + [("user", history.last!.1 + "\n" + context)], system: system) }
        let early = try prompt("Now: 10:01 Europe/Berlin.\nApp used before Rick: Safari.")
        let late = try prompt("Now: 10:02 Europe/Berlin.\nApp used before Rick: Mail.")

        let head = try render(tokenizer, Array(history.dropLast()), system: system)
        let boundary = commonPrefix(head, early)
        let toolClose = try #require(tokenizer.convertTokenToId("<tool|>"))
        let toolsEnd = try #require(early.lastIndex(of: toolClose))
        #expect(boundary > toolsEnd, "The cached prefix must cover every tool schema")
        #expect(commonPrefix(early, late) >= boundary)
        #expect(Double(boundary) / Double(early.count) > 0.8)

        // The next turn re-renders the answer and adds a turn. The earlier message keeps its context line, so the whole of this turn's prompt is replayed unchanged.
        let next = try render(tokenizer, Array(history.dropLast()) + [("user", history.last!.1 + "\nNow: 10:01 Europe/Berlin.\nApp used before Rick: Safari."), ("assistant", "Blueberry."), ("user", "Spell it.\nNow: 10:05 Europe/Berlin.")], system: system)
        #expect(next.starts(with: early[..<boundary]))
        #expect(commonPrefix(next, early) > boundary + 8, "The cached prefix now runs through the previous message and its context, not only to the start of it")
    }

    @Test func aClockInTheSystemPromptBreaksThePrefixBeforeTheToolSchemas() async throws {
        let tokenizer = try await TransformersTokenizerLoader().load(from: gemmaFolder)
        let history = [("user", "Name a color.")]
        let early = try render(tokenizer, history, system: system + "\nNow: 10:01 Europe/Berlin.")
        let late = try render(tokenizer, history, system: system + "\nNow: 10:02 Europe/Berlin.")
        let toolOpen = try #require(tokenizer.convertTokenToId("<|tool>"))
        let firstTool = try #require(early.firstIndex(of: toolOpen))
        #expect(commonPrefix(early, late) < firstTool)
    }
}
