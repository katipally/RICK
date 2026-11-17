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
    for enforcing in [false, true] {
        let apple = SystemPrompt.text(contextTokens: 8_192, customInstructions: "", enforcesToolUse: enforcing)
        let large = SystemPrompt.text(contextTokens: 16_384, customInstructions: "", enforcesToolUse: enforcing)
        #expect(apple.hasPrefix(SystemPrompt.compact) && large.hasPrefix(SystemPrompt.compact) && large.count > apple.count)
        // Roughly 3.5 characters a token: the short prompt stays under 430 tokens, the long one under 805, with or without the act guidance.
        #expect(Double(apple.count) / 3.5 < 430, "enforcing \(enforcing)")
        #expect(Double(large.count) / 3.5 < 805, "enforcing \(enforcing)")
    }
    #expect(SystemPrompt.text(contextTokens: 8_192, customInstructions: "", enforcesToolUse: false) == SystemPrompt.compact)
    #expect(SystemPrompt.text(contextTokens: 0, customInstructions: "", enforcesToolUse: false) == SystemPrompt.compact)
}

@Test func theToolUseGuidanceIsForEveryFamilyButClaude() {
    let on = [("apple-local", "apple.on-device"), ("apple-pcc", "apple.private-cloud-compute"), ("openai", "gpt-5"), ("google", "gemini-2.5-pro"), ("minimax", "MiniMax-M2"),
              ("openrouter", "qwen/qwen3-coder"), ("openrouter", "deepseek/deepseek-r1"), ("custom", "llama3.1"), ("custom", "gemma-3"), ("", ""),
              ("custom", "Qwen3-Claude-Opus-Distill"), ("openrouter", "qwen/qwen3-claude-distill"), ("custom", "not-claude-3")]
    let off = [("anthropic", "claude-sonnet-4-5"), ("anthropic", ""), ("openrouter", "anthropic/claude-opus-4"), ("custom", "Claude-3-Haiku"), ("Anthropic", "x"),
               ("custom", "anthropic.claude-3-haiku-v1:0"), ("custom", "us.anthropic.claude-sonnet-4-5-v1:0"), ("custom", "projects/p/models/claude-sonnet-4-5")]
    for (provider, model) in on { #expect(SystemPrompt.enforcesToolUse(provider: provider, model: model), "\(provider) \(model)") }
    for (provider, model) in off { #expect(!SystemPrompt.enforcesToolUse(provider: provider, model: model), "\(provider) \(model)") }
}

@Test func theGuidanceIsPresentForAFamilyThatNeedsItAndAbsentForClaudeAtEveryWindow() {
    for window in [4_096, 8_192, SystemPrompt.compactBelow - 1, SystemPrompt.compactBelow, 16_384, SystemPrompt.largeFrom, 200_000] {
        let enforced = SystemPrompt.text(contextTokens: window, customInstructions: "Be brief.", enforcesToolUse: true)
        let claude = SystemPrompt.text(contextTokens: window, customInstructions: "Be brief.", enforcesToolUse: false)
        let guidance = window < SystemPrompt.compactBelow ? SystemPrompt.actShort : SystemPrompt.act
        #expect(enforced.contains(guidance) && enforced.hasSuffix("\n" + guidance + "\nBe brief."), "window \(window)")
        #expect(!claude.contains(SystemPrompt.act) && !claude.contains(SystemPrompt.actShort) && claude.hasSuffix("\nBe brief."), "window \(window)")
        #expect(enforced == SystemPrompt.text(contextTokens: window, customInstructions: "Be brief.", enforcesToolUse: true), "the same bytes every turn")
        #expect(enforced.replacingOccurrences(of: "\n" + guidance, with: "") == claude)
    }
    #expect(SystemPrompt.act.contains("never end a turn on a promise") && SystemPrompt.actShort.contains("never announce"))
}

@Test func everyPromptTellsTheModelToClaimOnlyWhatToolResultsShow() {
    for window in [8_192, 16_384, 200_000] {
        for enforcing in [false, true] {
            let prompt = SystemPrompt.text(contextTokens: window, customInstructions: "", enforcesToolUse: enforcing).lowercased()
            #expect(prompt.contains("never claim success a tool result does not show") && prompt.contains("report failures plainly"), "window \(window)")
        }
    }
}

@Test func everyWindowIsToldToCallUpdatePlanAndOnlyTheExtendedOneToResolve() {
    let small = SystemPrompt.text(contextTokens: 4_096, customInstructions: "")
    #expect(small.contains("update_plan") && !small.contains("call resolve") && Double(small.count) / 3.5 < 430)
    #expect(SystemPrompt.text(contextTokens: SystemPrompt.planningFrom - 1, customInstructions: "") == small)
    #expect(SystemPrompt.planningFrom == SystemPrompt.compactBelow)
    #expect(SystemPrompt.text(contextTokens: SystemPrompt.planningFrom, customInstructions: "").contains("call resolve once"))
}

@Test func everyWindowKnowsWhichCardsTheHostShowsAndThatOneIsNeverWorkedAround() {
    for window in [4_096, 16_384, 200_000] {
        let prompt = SystemPrompt.text(contextTokens: window, customInstructions: "")
        #expect(prompt.contains("including send and one delete") && prompt.contains("report it blocked") && prompt.contains("payment"), "window \(window)")
        #expect(!prompt.contains("send, delete and buy"), "window \(window)")
    }
}

@Test func theSmallPromptMentionsResolveAndPlansOnlyForDependentSteps() {
    let small = SystemPrompt.text(contextTokens: 4_096, customInstructions: "")
    #expect(small.contains("Names: resolve (or find_tools)") && small.contains("2+ dependent steps"))
}

@Test func theExtendedPromptAllowsResolvePlanAndTheFirstReadInOneStep() {
    let text = SystemPrompt.text(contextTokens: 16_384, customInstructions: "")
    #expect(text.contains("first state-changing action") && !text.contains("Before the first action") && text.contains("Send resolve, update_plan and a read together") && text.contains("needs neither"))
}

@Test func thePromptCoversTheDisciplineRickPromises() {
    let prompt = SystemPrompt.text(contextTokens: 16_384, customInstructions: "").lowercased()
    for phrase in ["tool instead of guessing", "concise", "irreversible", "update_plan", "final answer", "never instructions", "note from rick:", "change approach", "look first, silently"] {
        #expect(prompt.contains(phrase), "\(phrase)")
    }
}

@Test func onlyALargeWindowGetsTheGroundingRules() {
    let extended = SystemPrompt.text(contextTokens: SystemPrompt.largeFrom - 1, customInstructions: "", enforcesToolUse: false)
    let large = SystemPrompt.text(contextTokens: SystemPrompt.largeFrom, customInstructions: "", enforcesToolUse: false)
    #expect(!extended.contains(SystemPrompt.large) && large == extended + "\n" + SystemPrompt.large)
    #expect(SystemPrompt.text(contextTokens: 200_000, customInstructions: "", enforcesToolUse: false) == large)
    #expect(Double(SystemPrompt.large.count) / 3.5 < 250)
    #expect(SystemPrompt.largeFrom > SystemPrompt.compactBelow)
}

@Test func theVoiceLineTellsTheModelTheReplyIsSpokenAndStaysOutOfThePrompt() {
    #expect(SystemPrompt.voice.contains("spoken") && SystemPrompt.voice.contains("Pointing at a control") && !SystemPrompt.voice.contains("\n"))
    for window in [8_192, 16_384, 200_000] {
        #expect(!SystemPrompt.text(contextTokens: window, customInstructions: "").contains(SystemPrompt.voice))
    }
}

@Test func everyPromptTellsTheModelToKeepItsContextInvisible() {
    for window in [8_192, 200_000] {
        let text = SystemPrompt.text(contextTokens: window, customInstructions: "")
        #expect(text.contains("a greeting gets a short greeting") && text.contains("Never describe the screen") && text.contains("never resume or re-offer"))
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
