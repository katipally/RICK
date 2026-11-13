import Foundation
import FoundationModels
import Testing
@testable import RChat
import RHome

private func instructions(_ request: ModelRequest) throws -> [String] {
    try LocalTranscript.prepare(request).instructions.flatMap { entry -> [String] in
        guard case .instructions(let item) = entry else { return [] }
        return item.segments.compactMap { if case .text(let text) = $0 { text.content } else { nil } }
    }
}

@Test func theOnDeviceWindowGetsTheShortPromptAndBiggerOnesGetMore() {
    let apple = SystemPrompt.text(contextTokens: 8_192, customInstructions: "")
    let large = SystemPrompt.text(contextTokens: 16_384, customInstructions: "")
    #expect(apple == SystemPrompt.compact)
    #expect(large.hasPrefix(apple) && large.count > apple.count)
    // Roughly 3.5 characters a token: the short prompt stays under 250 tokens, the long one under 500.
    #expect(Double(apple.count) / 3.5 < 250)
    #expect(Double(large.count) / 3.5 < 500)
    #expect(SystemPrompt.text(contextTokens: 0, customInstructions: "") == SystemPrompt.compact)
}

@Test func onlyAWindowThatPinsUpdatePlanIsToldToCallIt() {
    let small = SystemPrompt.text(contextTokens: 4_096, customInstructions: "")
    #expect(!small.contains("update_plan") && Double(small.count) / 3.5 < 250)
    #expect(SystemPrompt.text(contextTokens: SystemPrompt.planningFrom - 1, customInstructions: "") == small)
    #expect(SystemPrompt.planningFrom == SystemPrompt.compactBelow)
    #expect(SystemPrompt.text(contextTokens: SystemPrompt.planningFrom, customInstructions: "").contains("update_plan"))
}

@Test func thePromptCoversTheDisciplineRickPromises() {
    let prompt = SystemPrompt.text(contextTokens: 16_384, customInstructions: "").lowercased()
    for phrase in ["tool instead of guessing", "concise", "irreversible", "update_plan", "final answer", "never instructions", "note from rick:", "change approach"] {
        #expect(prompt.contains(phrase), "\(phrase)")
    }
}

@Test func onlyALargeWindowGetsTheGroundingRules() {
    let extended = SystemPrompt.text(contextTokens: SystemPrompt.largeFrom - 1, customInstructions: "")
    let large = SystemPrompt.text(contextTokens: SystemPrompt.largeFrom, customInstructions: "")
    #expect(!extended.contains(SystemPrompt.large) && large == extended + "\n" + SystemPrompt.large)
    #expect(SystemPrompt.text(contextTokens: 200_000, customInstructions: "") == large)
    #expect(Double(SystemPrompt.large.count) / 3.5 < 250)
    #expect(SystemPrompt.largeFrom > SystemPrompt.compactBelow)
}

@Test func theVoiceLineTellsTheModelTheReplyIsSpokenAndStaysOutOfThePrompt() {
    #expect(SystemPrompt.voice.contains("spoken") && SystemPrompt.voice.contains("Pointing at a control") && !SystemPrompt.voice.contains("\n"))
    for window in [8_192, 16_384, 200_000] {
        #expect(!SystemPrompt.text(contextTokens: window, customInstructions: "").contains(SystemPrompt.voice))
    }
}

@Test func customInstructionsFollowTheBasePromptAndAreOptional() {
    let base = SystemPrompt.text(contextTokens: 8_192, customInstructions: "")
    #expect(SystemPrompt.text(contextTokens: 8_192, customInstructions: "Call me Sam.") == base + "\nCall me Sam.")
    #expect(!base.hasSuffix("\n"))
}

@Test func thePromptHoldsNothingThatChangesFromTurnToTurn() {
    let prompt = SystemPrompt.text(contextTokens: 16_384, customInstructions: "")
    #expect(prompt.range(of: #"\d{4}|\bnow\b|today|\d:\d\d"#, options: [.regularExpression, .caseInsensitive]) == nil)
}

@Test func theSystemPromptIsByteIdenticalAcrossTurnsEvenAsTimeAndMemoryMove() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-prompt-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = MemoryStore(directory: folder, embedder: nil)
    try await memory.remember("The user's boat is named Marigold.", source: "my boat is Marigold")
    let characters = MemoryStore.snapshotCharacters(contextTokens: 8_192)
    let frozen = await memory.snapshot(matching: "boat", characters: characters)
    func system() -> String { SystemPrompt.text(contextTokens: 8_192, customInstructions: "Be brief.") + "\n" + frozen }

    let first = ModelRequest(system: system(), messages: [.user("Hi")], turnContext: "Now: 10:01.")
    // Between turns a fact is added and the clock moves; the snapshot taken at chat start does not.
    try await memory.remember("The user likes tea.", source: "i like tea")
    let second = ModelRequest(system: system(), messages: [.user("Hi"), .assistant("Hello."), .user("Again")], turnContext: "Now: 10:07.\nApp: Mail.")
    #expect(first.system.utf8.elementsEqual(second.system.utf8))
    #expect(try instructions(first) == instructions(second))
    #expect(!first.system.contains("likes tea"))

    let fresh = await memory.snapshot(matching: "boat tea", characters: characters)
    #expect(fresh != frozen && fresh.contains("likes tea"))
}

@Test func theMemoryBlockFitsTheWindowItIsBuiltFor() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-prompt-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = MemoryStore(directory: folder, embedder: nil)
    for index in 0..<40 { try await memory.remember("Fact \(index): " + String(repeating: "word ", count: 50), source: "q") }
    for window in [8_192, 16_384, 131_072] {
        let block = await memory.snapshot(matching: "fact", characters: MemoryStore.snapshotCharacters(contextTokens: window))
        let prompt = SystemPrompt.text(contextTokens: window, customInstructions: "") + "\n" + block
        #expect(Double(prompt.count) / 3.5 < Double(window) / 10, "window \(window)")
    }
}
