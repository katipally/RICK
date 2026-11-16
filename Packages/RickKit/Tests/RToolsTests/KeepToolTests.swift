import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RTools

@MainActor
struct KeepToolTests {
    private func call(_ fields: [String: String]) -> GeneratedContent { try! GeneratedContent(json: String(decoding: JSONSerialization.data(withJSONObject: fields), as: UTF8.self)) }
    private func text(_ content: GeneratedContent, _ field: String) throws -> String { try content.value(String.self, forProperty: field) }

    @Test func keepSavesTextAndTheLastResultAndFillsLaterArguments() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tool = KeepTool(gate: h.gate)
        #expect(try await tool.call(arguments: .init(name: "page", text: "Q3 numbers")).contains("Kept page (10 characters)"))
        tool.values.record(result: "table rows")
        _ = try await tool.call(arguments: .init(name: "rows", text: nil))
        let filled = tool.values.resolve(call(["title": "{{page}}", "body": "a {{rows}} b {{page}}"]))
        #expect(try text(filled.arguments, "title") == "Q3 numbers")
        #expect(try text(filled.arguments, "body") == "a table rows b Q3 numbers")
        #expect(filled.unknown.isEmpty && h.presenter.asked.isEmpty)
    }

    @Test func aValueIsNotSearchedAgainAndAnUnknownNameStaysAsTyped() throws {
        let values = TurnValues()
        _ = try values.keep("a", text: "{{b}} and \"quoted\"")
        _ = try values.keep("b", text: "never")
        let filled = values.resolve(call(["x": "{{a}} {{nope}}"]))
        #expect(try text(filled.arguments, "x") == "{{b}} and \"quoted\" {{nope}}")
        #expect(filled.unknown == ["nope"])
        let untouched = values.resolve(call(["x": "{{nope}}"]))
        #expect(try text(untouched.arguments, "x") == "{{nope}}" && untouched.unknown == ["nope"])
    }

    @Test func aValueInsideArgumentsJSONIsEscapedSoTheInnerJSONStaysValid() throws {
        let values = TurnValues()
        _ = try values.keep("t", text: "line1\n\"two\"")
        let filled = values.resolve(call(["tool": "x", "argumentsJSON": "{\"text\":\"{{t}}\"}"]))
        let inner = try JSONSerialization.jsonObject(with: Data(try text(filled.arguments, "argumentsJSON").utf8)) as? [String: String]
        #expect(inner?["text"] == "line1\n\"two\"")
    }

    @Test func sizeAndCountAreCapped() throws {
        let values = TurnValues()
        #expect(throws: ChatError.self) { try values.keep("big", text: String(repeating: "x", count: TurnValues.maxValue + 1)) }
        _ = try values.keep("max", text: String(repeating: "x", count: TurnValues.maxValue))
        for n in 1..<TurnValues.maxCount { _ = try values.keep("v\(n)", text: "x") }
        #expect(throws: ChatError.self) { try values.keep("extra", text: "x") }
        _ = try values.keep("v1", text: "replaced")
        #expect(throws: ChatError.self) { try values.keep("bad name", text: "x") }
        #expect(throws: ChatError.self) { try TurnValues().keep("empty", text: nil) }
    }

    @Test func eachTurnStartsWithNoValues() throws {
        let h = Harness()
        defer { h.cleanUp() }
        let first = RickTools.keep(approver: h.approver, trace: h.trace) as? any ValueCarrying
        let second = RickTools.keep(approver: h.approver, trace: h.trace) as? any ValueCarrying
        _ = try first?.values.keep("a", text: "kept")
        #expect(second?.values.resolve(call(["x": "{{a}}"])).unknown == ["a"])
    }
}
