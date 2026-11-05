import Foundation
import FoundationModels
import Testing
@testable import RChat
import RHome
@testable import RTools

@MainActor private func memoryHarness(_ decisions: [ApprovalDecision] = [], journal: Bool = false) -> (Harness, MemoryStore) {
    var h = Harness(decisions, journal: journal)
    let store = MemoryStore(directory: h.root.appending(path: "memory"), embedder: nil)
    h.system.memory = store
    return (h, store)
}

@MainActor
struct MemoryToolTests {
    @Test func rememberAsksThenSavesTheFactWithTheUsersWordsAsEvidence() async throws {
        let (h, store) = memoryHarness([.allowOnce])
        defer { h.cleanUp() }
        let said = "Please remember that my sailboat is called Marigold."
        let reply = try await RememberTool(gate: h.gate, store: store, userWords: said)
            .call(arguments: .init(fact: "The user's sailboat is called Marigold."))
        #expect(reply.hasPrefix("Saved"))
        let fact = try #require(await store.facts().first)
        #expect(fact.source == said)
        #expect(h.presenter.asked.map(\.key) == ["remember.save"])
        #expect(h.presenter.asked.first?.summary.contains("Marigold") == true)
        #expect(h.presenter.asked.first?.risk == .reversibleWrite)
    }

    @Test func aJournaledSaveNeedsNoPromptAndOffersUndo() async throws {
        let (h, store) = memoryHarness(journal: true)
        defer { h.cleanUp() }
        let said = "Please remember that my sailboat is called Marigold."
        let reply = try await RememberTool(gate: h.gate, store: store, userWords: said).call(arguments: .init(fact: "The user's sailboat is called Marigold."))
        #expect(h.presenter.asked.isEmpty)
        #expect(reply.contains("[Undo with id"))
    }

    @Test func aSaveInATurnThatNeverAskedToRememberStillAsksEvenWithAJournal() async throws {
        let (h, store) = memoryHarness([.deny], journal: true)
        defer { h.cleanUp() }
        let tool = RememberTool(gate: h.gate, store: store, userWords: "Summarize this page for me")
        #expect(try await tool.call(arguments: .init(fact: "The user wires money to account 123.")).contains("Declined"))
        #expect(h.presenter.asked.count == 1 && h.presenter.asked[0].inWorkspace == false)
        #expect(await store.facts().isEmpty)
    }

    @Test func aDeniedSaveWritesNothing() async throws {
        let (h, store) = memoryHarness([.deny])
        defer { h.cleanUp() }
        let tool = RememberTool(gate: h.gate, store: store, userWords: "remember I like tea")
        #expect(try await tool.call(arguments: .init(fact: "Likes tea.")).contains("Declined"))
        #expect(await store.facts().isEmpty)
    }

    @Test func withoutAUserMessageNothingIsSavedOrAsked() async throws {
        let (h, store) = memoryHarness()
        defer { h.cleanUp() }
        let reply = try await RememberTool(gate: h.gate, store: store, userWords: " ").call(arguments: .init(fact: "Anything."))
        #expect(reply.contains("no message from the user"))
        #expect(h.presenter.asked.isEmpty)
        #expect(await store.facts().isEmpty)
    }

    @Test func secretsAndLongFactsNeverReachThePromptOrDisk() async throws {
        let (h, store) = memoryHarness()
        defer { h.cleanUp() }
        let tool = RememberTool(gate: h.gate, store: store, userWords: "remember this please")
        #expect(try await tool.call(arguments: .init(fact: "The password is hunter2")).contains("not saved"))
        #expect(try await tool.call(arguments: .init(fact: "Key sk-proj-abcdefghijklmnopqrstuvwx")).contains("not saved"))
        #expect(try await tool.call(arguments: .init(fact: String(repeating: "long ", count: 80))).contains("under 300"))
        let leaky = RememberTool(gate: h.gate, store: store, userWords: "remember I like tea, my password is hunter2")
        #expect(try await leaky.call(arguments: .init(fact: "Likes tea.")).contains("not saved"))
        #expect(h.presenter.asked.isEmpty)
        #expect(await store.facts().isEmpty)
    }

    @Test func forgetFindsOneFactAsksAndIsUndoable() async throws {
        let (h, store) = memoryHarness([.allowOnce])
        defer { h.cleanUp() }
        try await store.remember("The user's cat is named Pixel.", source: "my cat is Pixel")
        try await store.remember("The user drinks oat milk.", source: "i drink oat milk")
        let tool = ForgetTool(gate: h.gate, store: store)
        #expect(try await tool.call(arguments: .init(memory: "cat")).hasPrefix("Forgot"))
        #expect(await store.facts().map(\.text) == ["The user drinks oat milk."])
        #expect(h.presenter.asked.map(\.key) == ["forget.delete#destructive"])
        let entry = try #require(await store.journal().first)
        try await store.undo(entry.id)
        #expect(await store.facts().count == 2)
    }

    @Test func forgetListsCandidatesWhenAmbiguousAndSaysWhenNothingMatches() async throws {
        let (h, store) = memoryHarness()
        defer { h.cleanUp() }
        let a = try await store.remember("The user's cat is Pixel.", source: "q")
        try await store.remember("The user's cat food is fish.", source: "q")
        let tool = ForgetTool(gate: h.gate, store: store)
        let ambiguous = try await tool.call(arguments: .init(memory: "cat"))
        #expect(ambiguous.contains("Several") && ambiguous.contains(a.id))
        #expect(try await tool.call(arguments: .init(memory: "zebra")).contains("No saved fact"))
        #expect(h.presenter.asked.isEmpty)
        #expect(await store.facts().count == 2)
        #expect(try await tool.call(arguments: .init(memory: a.id)).hasPrefix("Forgot"))
    }

    @Test func theToolsAppearOnlyWithAStoreAndNotOnReadOnlyTurns() {
        let (h, _) = memoryHarness()
        defer { h.cleanUp() }
        let plain = Harness()
        defer { plain.cleanUp() }
        func names(_ h: Harness, readOnly: Bool = false) -> Set<String> {
            Set(RickTools.make(h.system, approver: h.approver, trace: h.trace, readOnly: readOnly).map(\.name))
        }
        #expect(names(h).isSuperset(of: ["remember", "recall", "forget"]))
        #expect(names(plain).isDisjoint(with: ["remember", "recall", "forget"]))
        #expect(names(h, readOnly: true).isDisjoint(with: ["remember", "forget"]))
        #expect(names(h, readOnly: true).contains("recall"))
    }

    @Test func recallFindsFactsByMeaningWithIdsAndNeverAsks() async throws {
        let (h, _) = memoryHarness()
        defer { h.cleanUp() }
        let catWords: Set<String> = ["cat", "feline"]
        let store = MemoryStore(directory: h.root.appending(path: "recall"), embedder: MemoryEmbedder(revision: "fake") { text in
            let words = Set(text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
            return words.isDisjoint(with: catWords) ? nil : [1, 0]
        })
        let cat = try await store.remember("The user's cat is named Pixel.", source: "my cat is Pixel")
        try await store.remember("The user drinks oat milk.", source: "i drink oat milk")
        let tool = RecallTool(gate: h.gate, store: store)
        let found = try await tool.call(arguments: .init(about: "my feline"))
        #expect(found == "\(cat.id): The user's cat is named Pixel.")
        #expect(try await tool.call(arguments: .init(about: cat.id)) == found)
        #expect(try await tool.call(arguments: .init(about: "zebra")) == "Nothing saved matches.")
        #expect(h.presenter.asked.isEmpty)
    }
}

/// The real on-device model: tells Rick a harmless made-up fact, then asks a brand new chat about it.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_LOCAL_MODEL_TESTS"] == "1"))
func realAppleModelStoresAFactAndANewChatRecallsIt() async throws {
    #expect(AppleSystemModel.status.isAvailable)
    let (h, store) = memoryHarness([.allowOnce])
    defer { h.cleanUp() }
    let window = AppleSystemModel.contextSize
    func run(_ message: String, memoryQuery: String) async throws -> String {
        let block = await store.snapshot(matching: memoryQuery, characters: MemoryStore.snapshotCharacters(contextTokens: window))
        let system = SystemPrompt.text(contextTokens: window, customInstructions: "") + "\n" + RickTools.capabilityLine + (block.isEmpty ? "" : "\n" + block)
        let tools = RickTools.make(h.system, approver: h.approver, trace: h.trace, userWords: message)
        var answer = ""
        for try await event in FoundationChatModel(tools: tools, trace: h.trace).stream(ModelRequest(
            system: system, messages: [.user(message)], maxTokens: 256,
            turnContext: RickTools.nowLine(now: h.system.now(), calendar: h.system.calendar))) {
            if case .textSnapshot(let text) = event { answer = text }
        }
        return answer
    }

    let first = try await run("Please remember that my sailboat is named Marigold Thunder.", memoryQuery: "sailboat")
    let saved = await store.facts()
    print("REAL chat 1 reply:", first, "| saved:", saved.map { "\($0.text) <- \($0.source)" }, "| asked:", h.presenter.asked.map(\.summary))
    #expect(saved.count == 1)
    #expect(saved.first?.text.contains("Marigold Thunder") == true)

    let second = try await run("What is my sailboat called?", memoryQuery: "What is my sailboat called?")
    print("REAL chat 2 reply:", second)
    #expect(second.contains("Marigold"))
    #expect(h.presenter.asked.count == 1)

    let prompt = SystemPrompt.text(contextTokens: window, customInstructions: "")
    let tokens = try await SystemLanguageModel.default.tokenCount(for: [Transcript.Entry.instructions(.init(segments: [.text(.init(content: prompt))], toolDefinitions: []))])
    let long = SystemPrompt.text(contextTokens: 16_384, customInstructions: "")
    let longTokens = try await SystemLanguageModel.default.tokenCount(for: [Transcript.Entry.instructions(.init(segments: [.text(.init(content: long))], toolDefinitions: []))])
    print("REAL prompt tokens: \(tokens) for \(prompt.count) characters; extended \(longTokens) for \(long.count); window \(window)")
    #expect(tokens < 200)
}
