import RHome
import RCore
import RStore

/// The saved facts that shaped one reply: those in the memory block the conversation read when it began, and those `memory search` returned during the turn.
struct MemoryUse: Equatable {
    let snapshot: [String]
    let recalled: [String]
    /// Each fact's text as the reply used it, by id, so the note reads the same after the fact is edited or forgotten.
    var texts: [String: String] = [:]

    var ids: [String] { recalled + snapshot.filter { !recalled.contains($0) } }
    var isEmpty: Bool { snapshot.isEmpty && recalled.isEmpty }

    /// True once the fact was forgotten and its text scrubbed from the note.
    func isForgotten(_ id: String) -> Bool { texts[id]?.isEmpty == true }

    init(snapshot: [String], recalled: [String], texts: [String: String] = [:]) {
        self.snapshot = snapshot; self.recalled = recalled; self.texts = texts
    }

    /// The use a reply saved with its history row. Nil when it saved none.
    init?(stored: [SessionManager.MemoryUsed]) {
        guard !stored.isEmpty else { return nil }
        self.init(snapshot: stored.filter { !$0.recalled }.map(\.factID), recalled: stored.filter(\.recalled).map(\.factID),
                  texts: Dictionary(stored.map { ($0.factID, $0.text) }, uniquingKeysWith: { first, _ in first }))
    }

    /// The use to save now: a fact already forgotten keeps an empty text, so its note shows as forgotten from the start.
    static func recording(snapshot: [String], recalled: [String], in store: MemoryStore) async -> MemoryUse {
        var texts: [String: String] = [:]
        for id in snapshot + recalled { texts[id] = await store.fact(id: id)?.text ?? "" }
        return MemoryUse(snapshot: snapshot, recalled: recalled, texts: texts)
    }

    /// What is saved with the reply: the facts whose text is known, recalled ones first.
    var stored: [SessionManager.MemoryUsed] {
        ids.compactMap { id in texts[id].map { .init(factID: id, text: $0, recalled: recalled.contains(id)) } }
    }
}

enum MemoryProvenance {
    /// The ids of the facts a memory block lists, in block order. The block is a header and one "- fact" line each, so a fact matches by its line (its text and dates).
    /// A fact that was edited or forgotten since the block was read matches nothing. O(block lines + facts).
    static func ids(in block: String, facts: [MemoryFact]) -> [String] {
        let byText = Dictionary(facts.map { ($0.labeled, $0.id) }, uniquingKeysWith: { first, _ in first })
        return block.split(separator: "\n").compactMap { line in line.hasPrefix("- ") ? byText[String(line.dropFirst(2))] : nil }
    }
}

/// The memory block each recent turn's prompt carried, by task, until the chat takes it. Bounded, so turns nobody takes (background tasks) do not pile up.
@MainActor
final class TurnMemoryLog {
    static let kept = 16
    private var blocks: [(task: TaskID, block: String)] = []

    func note(_ block: String, for task: TaskID?) {
        guard let task, !block.isEmpty else { return }
        blocks.removeAll { $0.task == task }
        blocks.append((task, block))
        if blocks.count > Self.kept { blocks.removeFirst() }
    }

    func take(_ task: TaskID) -> String? {
        blocks.firstIndex { $0.task == task }.map { blocks.remove(at: $0).block }
    }
}
