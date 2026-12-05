import Foundation
import FoundationModels
import RChat
import RHome

private extension ToolGate {
    /// The change as a card with an Undo that runs `memory_edit`, when the journal kept it.
    func showMemoryChange(_ text: String) {
        guard let id = journaled, let card = try? WidgetTree.notice(text, undo: WidgetAction(tool: "memory_edit", args: ["action": "undo", "id": .text(id)])) else { return }
        attach(card, fallback: text)
    }
}

/// The device a forget names in its tombstone, as the Memory screens name it.
#if os(iOS)
private let thisDevice = "iPhone"
#else
private let thisDevice = "Mac"
#endif

@Generable public enum MemoryAction: String, Sendable { case save, search, delete, profile }

@Generable public struct MemoryArguments: Sendable {
    public var action: MemoryAction
    @Guide(description: "save: a short sentence, for example: The user's cat is named Pixel. search: what to look for, in your own words, or a fact's id. delete: the user's words for what to forget, or a fact's id. profile: one line as Label: value, such as Name: Sam; empty value removes it") public var text: String
    @Guide(description: "save: preference (how the user wants things done), plan, event, possession or fact (the default)") public var kind: String?
    @Guide(description: "save: the last day the fact holds as YYYY-MM-DD, for something temporary. Leave out for a lasting fact") public var until: String?
    @Guide(description: "save: the id of a saved fact this one corrects or replaces, from memory search. The old one is archived") public var replaces: String?
}

public struct MemoryTool: Tool, ConcurrentRead, ReadOnlyCall {
    public let name = "memory"
    public let description = "Save, search or delete what you remember about the user; search for anything they ask what they told you. Save only facts true in every session: the user's preferences and stable facts about them and their setup. Task procedures belong in skills, not here. Write facts, not instructions: \"User prefers short replies\", not \"Always reply short\". To forget, call delete with their words, no search first; it forgets one fact, and memory_edit delete_all forgets every match. Never secrets."
    static let limit = 5
    let gate: ToolGate
    let store: MemoryStore
    /// The user's latest message. It is kept with the fact as the evidence, so what the model writes can always be checked against it.
    let userWords: String
    /// An agent's memory namespace: it reads that and the shared memory, and saves and deletes only in it.
    var namespace: String?
    private static let askedToRemember = ["remember", "forget", "keep in mind", "note that", "memorize", "memorise"]
    public init(gate: ToolGate, store: MemoryStore, userWords: String, namespace: String? = nil) { self.gate = gate; self.store = store; self.userWords = userWords; self.namespace = namespace }
    package static let outsideReason = "This chat holds a web page, mail, file, screen text or other outside content, so Rick asks before changing what it remembers."

    /// Whether a memory write may skip its card: the person asked for it in this message, the new text rests on their words, and it is not sensitive.
    static func skipsCard(for text: String, words: String, asked: [String]) -> Bool {
        asked.contains { words.localizedCaseInsensitiveContains($0) } && MemorySuggestions.isGrounded(text, in: words) && !MemorySuggestions.isSensitive(text)
    }

    /// Background work and watches have no one to say what is worth keeping, and what they read may have been shaped by a page or mail, so they never change memory.
    package static func attended(_ gate: ToolGate) throws {
        guard !["task", "watch"].contains(gate.caller) else { throw ChatError.invalidRequest("Background work cannot change what Rick remembers. Nothing was changed; mention it in your report instead.") }
    }

    public func call(arguments a: MemoryArguments) async throws -> String {
        if a.action != .search { try Self.attended(gate) }
        return switch a.action {
        case .save: try await save(a)
        case .search: try await search(a.text)
        case .delete: try await delete(a.text)
        case .profile: try await profile(a.text)
        }
    }

    public func isReadOnly(_ a: MemoryArguments) -> Bool { a.action == .search }

    public func runsUnasked(_ a: MemoryArguments) async -> Bool {
        guard a.action == .search else { return false }
        return await gate.runsUnasked(name, "search", ask: { nil })
    }

    private func save(_ a: MemoryArguments) async throws -> String {
        let text = a.text
        var kind = MemoryKind.fact
        return try await gate.run(name, "save", Page.clip(text, 60), ask: {
            let (fact, quote) = try MemoryStore.checked(fact: text, source: userWords)
            if let named = a.kind.nonEmpty?.lowercased() {
                guard let parsed = MemoryKind(rawValue: named) else { throw ChatError.invalidRequest("kind must be one of \(MemoryKind.allCases.map(\.rawValue).joined(separator: ", ")). Nothing was saved.") }
                kind = parsed
            }
            _ = try MemoryStore.checked(date: a.until)
            var old: MemoryFact?
            if let id = a.replaces.nonEmpty {
                guard let found = await store.list(namespace: namespace).first(where: { $0.id == id }) else { throw ChatError.invalidRequest("No saved fact has the id \(id) to replace. Nothing was saved.") }
                old = found
            }
            // A page or mail in context can tell the model what to save, so only the person's own ask, for a fact in their words and not sensitive, skips the card, and never once outside content is in the chat.
            let tainted = TrustSeed.isAnyOutsideInContext
            let skips = Self.skipsCard(for: fact, words: userWords, asked: Self.askedToRemember)
            return Ask("Remember: \(fact)" + (a.until.nonEmpty.map { " (until \($0))" } ?? "") + (old.map { "\nReplaces: \($0.text)" } ?? "") + "\nYou said: “\(Page.clip(quote, 200))”", .reversibleWrite, workspace: skips && !tainted, alwaysAsk: tainted ? Self.outsideReason : nil)
        }) {
            let saved = try await store.remember(text, source: userWords, origin: namespace ?? "chat", kind: kind, until: a.until.nonEmpty, replacing: a.replaces.nonEmpty, writer: .turn(.tool))
            if let change = await store.lastChange(of: saved.id) { await gate.keepUndo(name, "Remember: \(Page.clip(saved.text, 80))", .revertMemory(entry: change.id)) }
            return "Saved. It will show up in new chats."
        }
    }

    private func profile(_ text: String) async throws -> String {
        try await gate.run(name, "profile", Page.clip(text, 60), ask: {
            guard text.contains(":") else { throw MemoryError.profileLine }
            let tainted = TrustSeed.isAnyOutsideInContext
            return Ask("Update your profile: \(Page.clip(text, 200))", .reversibleWrite, workspace: !tainted && Self.skipsCard(for: text, words: userWords, asked: Self.askedToRemember), alwaysAsk: tainted ? Self.outsideReason : nil)
        }) {
            try await store.updateProfile(text)
            if let change = await store.lastChange(of: MemoryStore.profileID) { await gate.keepUndo(name, "Profile: \(Page.clip(text, 80))", .revertMemory(entry: change.id)) }
            return "Saved. It will show up in new chats."
        }
    }

    private func search(_ text: String) async throws -> String {
        try await gate.run(name, "search", Page.clip(text, 60), ask: { nil }) {
            let found = await store.search(text, limit: Self.limit, namespace: namespace)
            if let task = gate.taskID { await store.noteRecalled(found.map(\.id), task: task) }
            return found.isEmpty ? "Nothing saved matches." : found.map { MemoryTrust.line(id: $0.id, text: $0.text, source: $0.source) }.joined(separator: "\n")
        }
    }

    private func delete(_ text: String) async throws -> String {
        var target: MemoryFact?
        return try await gate.run(name, "delete", Page.clip(text, 60), ask: {
            let matches = await store.forgetCandidates(text, namespace: namespace).filter { namespace == nil || $0.origin == namespace }
            guard let only = matches.first else { throw ChatError.invalidRequest("No saved fact matches. Nothing was deleted.") }
            guard matches.count == 1 else {
                throw ChatError.invalidRequest("Several saved facts match. Nothing was deleted. Ask the user which, call delete again with one id, or use memory_edit delete_all if they meant every one:\n" + matches.map { "\($0.id): \($0.text)" }.joined(separator: "\n"))
            }
            target = only
            return Ask("Forget: \(only.text)", .destructive, alwaysAsk: TrustSeed.isAnyOutsideInContext ? Self.outsideReason : nil)
        }) {
            guard let target else { return "Nothing was deleted." }
            try await store.forget(id: target.id, reason: "You asked to forget it.", device: thisDevice)
            if let change = await store.lastChange(of: target.id) { await gate.keepUndo(name, "Forget: \(Page.clip(target.text, 80))", .revertMemory(entry: change.id)) }
            gate.showMemoryChange("Forgot: \(Page.clip(target.text, 120))")
            return "Forgot it. It stays in this chat's prompt but not in new chats."
        }
    }
}

@Generable public enum MemoryEditAction: String, Sendable { case list, revise, pin, unpin, undo, delete_all }

@Generable public struct MemoryEditArguments: Sendable {
    public var action: MemoryEditAction
    @Guide(description: "revise, pin, unpin: the fact's id from memory search or list. undo: the id a change gave") public var id: String?
    @Guide(description: "revise: the corrected sentence. delete_all: the user's words for what to forget, when they mean every fact that matches") public var text: String?
    @Guide(description: "list: where to continue, from the previous page's hint") public var offset: Int?
}

/// Manages what Rick remembers beyond saving and forgetting one fact: list it, correct a fact in place, undo a change, or forget everything that matches. It stays apart from `memory`, which is in most prompts, so its schema is only paid for when it is used.
public struct MemoryEditTool: Tool, ReadOnlyCall {
    public let name = "memory_edit"
    public let description = "Manage what you remember about the user beyond one fact: list every saved fact, revise one in place, pin one so it is always in mind (unpin to stop), undo a memory change, delete_all that match. Saving, searching and forgetting one fact is memory."
    static let pageSize = 20
    package static let deleteAllLimit = 20
    let gate: ToolGate
    let store: MemoryStore
    let userWords: String
    public init(gate: ToolGate, store: MemoryStore, userWords: String) { self.gate = gate; self.store = store; self.userWords = userWords }
    private static let askedToChange = ["update", "correct", "change", "revise", "edit", "fix", "actually", "instead", "wrong", "undo", "revert", "take that back"]
    private static let askedToPin = ["pin", "keep in mind", "always remember", "don't forget", "stop"]

    public func isReadOnly(_ a: MemoryEditArguments) -> Bool { a.action == .list }

    public func call(arguments a: MemoryEditArguments) async throws -> String {
        if a.action != .list { try MemoryTool.attended(gate) }
        return switch a.action {
        case .list: try await list(a.offset)
        case .revise: try await revise(id: a.id, text: a.text ?? "")
        case .pin: try await pin(id: a.id, true)
        case .unpin: try await pin(id: a.id, false)
        case .undo: try await undo(a.id)
        case .delete_all: try await deleteAll(a.text ?? "")
        }
    }

    private func list(_ offset: Int?) async throws -> String {
        try await gate.run(name, "list", ask: { nil }) {
            let facts = await store.list()
            let start = max(offset ?? 0, 0)
            gate.showList("Saved facts", facts.dropFirst(start).prefix(Self.pageSize).map { WidgetNode.Item(title: Page.clip($0.text, 120)) })
            return Page.lines(facts.map { "\($0.id): \($0.text)" + ($0.pinned ? " (pinned)" : "") }, offset: offset, size: Self.pageSize, empty: "Nothing saved.")
        }
    }

    private func ownFact(_ id: String?) async throws -> MemoryFact {
        guard let id = id.nonEmpty, let fact = await store.list().first(where: { $0.id == id }) else {
            throw ChatError.invalidRequest("Give id of a saved fact, from search or list.")
        }
        return fact
    }

    private func revise(id: String?, text: String) async throws -> String {
        try await gate.run(name, "revise", Page.clip(text, 60), ask: {
            let old = try await ownFact(id)
            let (fact, _) = try MemoryStore.checked(fact: text, source: old.source.isEmpty ? text : old.source)
            let tainted = TrustSeed.isAnyOutsideInContext
            return Ask("Change: \(old.text)\nTo: \(fact)", .reversibleWrite, workspace: !tainted && MemoryTool.skipsCard(for: fact, words: userWords, asked: Self.askedToChange), alwaysAsk: tainted ? MemoryTool.outsideReason : nil)
        }) {
            let saved = try await store.revise(id: try await ownFact(id).id, text: text, writer: .turn(.tool))
            if let change = await store.lastChange(of: saved.id) { await gate.keepUndo(name, "Revise: \(Page.clip(saved.text, 80))", .revertMemory(entry: change.id)) }
            gate.showMemoryChange("Changed to: \(Page.clip(saved.text, 120))")
            return "Changed. It will show up in new chats."
        }
    }

    private func pin(id: String?, _ on: Bool) async throws -> String {
        try await gate.run(name, on ? "pin" : "unpin", id ?? "", ask: {
            let fact = try await ownFact(id)
            let tainted = TrustSeed.isAnyOutsideInContext
            return Ask((on ? "Always keep in mind: " : "Stop always keeping in mind: ") + fact.text, .reversibleWrite,
                       workspace: !tainted && Self.askedToPin.contains { userWords.localizedCaseInsensitiveContains($0) }, alwaysAsk: tainted ? MemoryTool.outsideReason : nil)
        }) {
            let fact = try await store.pin(id: try await ownFact(id).id, on)
            if let change = await store.lastChange(of: fact.id) { await gate.keepUndo(name, (on ? "Pin: " : "Unpin: ") + Page.clip(fact.text, 80), .revertMemory(entry: change.id)) }
            return on ? "Pinned. It is always in mind in new chats." : "Unpinned. It is kept in mind only while it fits."
        }
    }

    /// Takes the id a change gave, from the undo journal or the memory journal itself.
    private func undo(_ id: String?) async throws -> String {
        try await gate.run(name, "undo", id ?? "", ask: {
            _ = try await target(id)
            let tainted = TrustSeed.isAnyOutsideInContext
            return Ask("Undo a memory change", .reversibleWrite, workspace: !tainted && Self.askedToChange.contains { userWords.localizedCaseInsensitiveContains($0) }, alwaysAsk: tainted ? MemoryTool.outsideReason : nil)
        }) {
            let (id, journaled) = try await target(id)
            guard journaled, let undo = gate.undo else { try await store.undo(id); return "Reverted the memory change." }
            return try await undo.undo(id, using: UndoTargets(memory: store))
        }
    }

    /// The id, and whether the undo journal holds it. Throws when it is no memory change.
    private func target(_ id: String?) async throws -> (id: String, journaled: Bool) {
        guard let id = id.nonEmpty else { throw ChatError.invalidRequest("Give id from the change to undo.") }
        if let entry = await gate.undo?.entry(id) {
            guard case .revertMemory = entry.recipe else { throw ChatError.invalidRequest("\(id) is not a memory change.") }
            return (id, true)
        }
        guard await store.journal().contains(where: { $0.id == id }) else { throw ChatError.invalidRequest("No memory change has the id \(id).") }
        return (id, false)
    }

    private func deleteAll(_ text: String) async throws -> String {
        let planned = Planned<[MemoryFact]>()
        return try await gate.run(name, "delete_all", Page.clip(text, 60), ask: {
            let matches = planned.keep(try await forgettable(text))
            let shown = matches.prefix(8).map { "- " + Page.clip($0.text, 100) }.joined(separator: "\n")
            return Ask("Forget \(matches.count) saved facts:\n\(shown)" + (matches.count > 8 ? "\n(+\(matches.count - 8) more)" : ""), .destructive, askEveryTime: true)
        }) {
            let shown = try planned.take()
            guard Self.same(try await forgettable(text), shown) else { throw ChatError.invalidRequest("The saved facts changed after you were shown which to forget. Nothing was deleted. Ask again.") }
            var done: [String] = []
            for fact in shown {
                try await store.forget(id: fact.id, reason: "You asked to forget it.", device: thisDevice)
                done.append(fact.id + (await store.lastChange(of: fact.id).map { " (undo id \($0.id))" } ?? ""))
            }
            return "Forgot \(done.count) facts. Undo any with its id: " + done.joined(separator: ", ")
        }
    }

    /// Whether both lists hold the same facts with the same words, in any order.
    private static func same(_ a: [MemoryFact], _ b: [MemoryFact]) -> Bool {
        func keys(_ facts: [MemoryFact]) -> Set<String> { Set(facts.map { "\($0.id)\u{1F}\($0.text)" }) }
        return keys(a) == keys(b)
    }

    private func forgettable(_ text: String) async throws -> [MemoryFact] {
        let matches = await store.search(text, limit: Self.deleteAllLimit + 1)
        guard !matches.isEmpty else { throw ChatError.invalidRequest("No saved fact matches. Nothing was deleted.") }
        guard matches.count <= Self.deleteAllLimit else { throw ChatError.invalidRequest("More than \(Self.deleteAllLimit) facts match, over what one request may delete. Nothing was deleted. Narrow the words.") }
        return matches
    }
}
