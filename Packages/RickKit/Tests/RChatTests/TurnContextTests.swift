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

@Test func anOldMessageReplaysWithoutItsMomentaryLinesAndTheCurrentOneKeepsThem() throws {
    let context = ["Now: 10:01 UTC.", "Front app now: Mail.", "App used before Rick, bundleID (JSON): \"x\"", "This is only the app's identity, not a screen observation or permission to act.", TurnContext.glanceNote, "Role note."].joined(separator: "\n")
    var first = NeutralMessage.user("one")
    first.context = context
    var momentaryOnly = NeutralMessage.user("two")
    momentaryOnly.context = "Now: 10:02 UTC."
    let request = ModelRequest(system: "Stable.", messages: [first, .assistant("a"), momentaryOnly, .assistant("b"), .user("three")], turnContext: context)
    let prepared = try LocalTranscript.prepare(request)
    let replayed = prepared.history.flatMap(texts)
    #expect(replayed.contains("<rick_context>\nRole note.\n</rick_context>"))
    #expect(replayed.allSatisfy { !$0.contains("Now:") && !$0.contains("Front app") && !$0.contains("App used before") && !$0.contains("Rick's own view") })
    #expect(!replayed.contains { $0.contains("<rick_context>") && $0.contains("10:02") })
    #expect(texts(prepared.promptEntry).last == "<rick_context>\n" + context + "\n</rick_context>")

    let later = try LocalTranscript.prepare(ModelRequest(system: "Stable.", messages: request.messages + [.assistant("c"), .user("four")], turnContext: "Now: 10:09 UTC."))
    #expect(Array(later.history.flatMap(texts).prefix(replayed.count)) == replayed, "an old message replays the same on every later turn")
}
