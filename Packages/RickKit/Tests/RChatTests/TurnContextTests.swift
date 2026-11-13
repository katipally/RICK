import Foundation
import FoundationModels
import Testing
@testable import RChat

private func texts(_ entry: Transcript.Entry) -> [String] {
    let segments: [Transcript.Segment]
    switch entry {
    case .instructions(let item): segments = item.segments
    case .prompt(let item): segments = item.segments
    case .response(let item): segments = item.segments
    default: return []
    }
    return segments.compactMap { if case .text(let text) = $0 { text.content } else { nil } }
}

@Test func turnContextTravelsOnlyWithTheLatestPrompt() throws {
    let messages: [NeutralMessage] = [.user("one"), .assistant("answer"), .user("two")]
    let earlier = try LocalTranscript.prepare(ModelRequest(system: "Stable.", messages: messages, turnContext: "Now: 10:01."))
    let later = try LocalTranscript.prepare(ModelRequest(system: "Stable.", messages: messages, turnContext: "Now: 10:02.\nApp: Mail."))

    #expect(earlier.instructions.flatMap(texts) == later.instructions.flatMap(texts))
    #expect(earlier.history.flatMap(texts) == later.history.flatMap(texts))
    #expect(texts(earlier.promptEntry).first == "two")
    #expect(texts(later.promptEntry).last?.hasSuffix("<rick_context>\nNow: 10:02.\nApp: Mail.\n</rick_context>") == true)
    #expect(texts(earlier.promptEntry) != texts(later.promptEntry))
}

@Test func emptyTurnContextLeavesThePromptUnchanged() throws {
    let plain = try LocalTranscript.prepare(ModelRequest(messages: [.user("hello")]))
    #expect(texts(plain.promptEntry) == ["hello"])
}
