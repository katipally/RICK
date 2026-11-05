import Foundation
import FoundationModels
import RChat
import RHome

@Generable public struct RememberArguments: Sendable {
    @Guide(description: "A short sentence, for example: The user's cat is named Pixel.") public var fact: String
}

public struct RememberTool: Tool {
    public let name = "remember"
    public let description = "Save something the user asked you to remember, for future chats. Never secrets. Asks the user."
    let gate: ToolGate
    let store: MemoryStore
    /// The user's latest message. It is kept with the fact as the evidence, so what the model writes can always be checked against it.
    let userWords: String
    private static let askedToRemember = ["remember", "forget", "keep in mind", "note that", "memorize", "memorise"]

    public func call(arguments a: RememberArguments) async throws -> String {
        try await gate.run(name, "save", Page.clip(a.fact, 60), ask: {
            let (fact, quote) = try MemoryStore.checked(fact: a.fact, source: userWords)
            // Nothing grounds the fact in the user's words, so only a message that asks to remember skips the prompt. Any other message may be read by a page that tells the model to save something.
            let requested = Self.askedToRemember.contains { userWords.localizedCaseInsensitiveContains($0) }
            return Ask("Remember: \(fact)\nYou said: “\(Page.clip(quote, 200))”", .reversibleWrite, workspace: requested)
        }) {
            let saved = try await store.remember(a.fact, source: userWords)
            if let change = await store.journal().first(where: { $0.factID == saved.id }) { try? await gate.journal(name, "Remember: \(Page.clip(saved.text, 80))", .revertMemory(entry: change.id)) }
            return "Saved. It will show up in new chats."
        }
    }
}

@Generable public struct RecallArguments: Sendable {
    @Guide(description: "What to look for, in your own words, or a saved fact's id") public var about: String
}

public struct RecallTool: Tool {
    public let name = "recall"
    public let description = "Look up what you remember about the user, by meaning as well as by words. Gives each fact's id."
    let gate: ToolGate
    let store: MemoryStore
    static let limit = 5

    public func call(arguments a: RecallArguments) async throws -> String {
        try await gate.run(name, "search", Page.clip(a.about, 60), ask: { nil }) {
            let found = await store.search(a.about, limit: Self.limit)
            if let task = gate.taskID { await store.noteRecalled(found.map(\.id), task: task) }
            return found.isEmpty ? "Nothing saved matches." : found.map { "\($0.id): \($0.text)" }.joined(separator: "\n")
        }
    }
}

@Generable public struct ForgetArguments: Sendable {
    @Guide(description: "Words from the saved fact, or its id") public var memory: String
}

public struct ForgetTool: Tool {
    public let name = "forget"
    public let description = "Delete a saved fact by its words or id. Asks the user. Can be undone."
    let gate: ToolGate
    let store: MemoryStore

    public func call(arguments a: ForgetArguments) async throws -> String {
        var target: MemoryFact?
        return try await gate.run(name, "delete", Page.clip(a.memory, 60), ask: {
            let matches = await store.find(a.memory)
            guard let only = matches.first, matches.count == 1 else {
                throw ChatError.invalidRequest(matches.isEmpty ? "No saved fact matches. Nothing was deleted."
                    : "Several saved facts match. Call forget again with one id:\n" + matches.prefix(5).map { "\($0.id): \(Page.clip($0.text, 80))" }.joined(separator: "\n"))
            }
            target = only
            return Ask("Forget: \(only.text)", .destructive)
        }) {
            guard let target else { return "Nothing was deleted." }
            try await store.forget(id: target.id)
            if let change = await store.journal().first(where: { $0.factID == target.id }) { try? await gate.journal(name, "Forget: \(Page.clip(target.text, 80))", .revertMemory(entry: change.id)) }
            return "Forgot it. It stays in this chat's prompt but not in new chats."
        }
    }
}
