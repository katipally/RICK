import Foundation
import FoundationModels
import RChat
import RHome

@Generable public enum MemoryAction: String, Sendable { case save, search, delete }

@Generable public struct MemoryArguments: Sendable {
    public var action: MemoryAction
    @Guide(description: "save: a short sentence, for example: The user's cat is named Pixel. search: what to look for, in your own words, or a fact's id. delete: words from the fact, or its id") public var text: String
}

public struct MemoryTool: Tool, ConcurrentRead {
    public let name = "memory"
    public let description = "Save, search or delete what you remember about the user. save and delete ask; search gives fact ids. Never secrets."
    static let limit = 5
    let gate: ToolGate
    let store: MemoryStore
    /// The user's latest message. It is kept with the fact as the evidence, so what the model writes can always be checked against it.
    let userWords: String
    private static let askedToRemember = ["remember", "forget", "keep in mind", "note that", "memorize", "memorise"]

    public func call(arguments a: MemoryArguments) async throws -> String {
        switch a.action {
        case .save: try await save(a.text)
        case .search: try await search(a.text)
        case .delete: try await delete(a.text)
        }
    }

    public func runsUnasked(_ a: MemoryArguments) async -> Bool {
        guard a.action == .search else { return false }
        return await gate.runsUnasked(name, "search", ask: { nil })
    }

    private func save(_ text: String) async throws -> String {
        try await gate.run(name, "save", Page.clip(text, 60), ask: {
            let (fact, quote) = try MemoryStore.checked(fact: text, source: userWords)
            // Nothing grounds the fact in the user's words, so only a message that asks to remember skips the prompt. Any other message may be read by a page that tells the model to save something.
            let requested = Self.askedToRemember.contains { userWords.localizedCaseInsensitiveContains($0) }
            return Ask("Remember: \(fact)\nYou said: “\(Page.clip(quote, 200))”", .reversibleWrite, workspace: requested)
        }) {
            let saved = try await store.remember(text, source: userWords)
            if let change = await store.journal().first(where: { $0.factID == saved.id }) { try? await gate.journal(name, "Remember: \(Page.clip(saved.text, 80))", .revertMemory(entry: change.id)) }
            return "Saved. It will show up in new chats."
        }
    }

    private func search(_ text: String) async throws -> String {
        try await gate.run(name, "search", Page.clip(text, 60), ask: { nil }) {
            let found = await store.search(text, limit: Self.limit)
            if let task = gate.taskID { await store.noteRecalled(found.map(\.id), task: task) }
            return found.isEmpty ? "Nothing saved matches." : found.map { "\($0.id): \($0.text)" }.joined(separator: "\n")
        }
    }

    private func delete(_ text: String) async throws -> String {
        var target: MemoryFact?
        return try await gate.run(name, "delete", Page.clip(text, 60), ask: {
            let matches = await store.find(text)
            guard let only = matches.first, matches.count == 1 else {
                throw ChatError.invalidRequest(matches.isEmpty ? "No saved fact matches. Nothing was deleted."
                    : "Several saved facts match. Call memory delete again with one id:\n" + matches.prefix(5).map { "\($0.id): \(Page.clip($0.text, 80))" }.joined(separator: "\n"))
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
