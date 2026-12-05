import Foundation
import RHome

/// The memory note a conversation's prompt carries: the profile and what is always in mind, taken once and kept with the conversation, so the cached prefix holds from turn to turn.
/// It is taken again only when it is stale (`isStale`); a change in between reaches the model through `delta`, in the turn's context.
public struct MemorySnapshot: Codable, Sendable, Equatable {
    public var text: String
    public var takenAt: Date
    public var factIDs: [String]
    /// Each fact's line as `text` holds it, in `factIDs` order, so `delta` can say what no longer holds.
    public var lines: [String]
    public var aboutYou: String
    public var limit: Int
    /// The conversation's fold count when taken. A fold moves the cached prefix anyway, so the note is taken again then.
    public var folds = 0

    static let header = "What you know about the user: their profile, then facts they said or confirmed. Follow them; use memory search for anything else they told you:"
    /// Past this many characters of `delta` the note is taken again, since one cache miss costs less than carrying the changes on every turn.
    public static let deltaLimit = 1_500

    /// Empty text when there is no profile and no fact in mind. O(facts).
    public static func take(_ core: MemoryCore, now: Date) -> MemorySnapshot {
        let lines = core.facts.map { "- " + $0.labeled }
        let body = core.aboutYou.split(separator: "\n").map { "\n[profile] " + $0 }.joined() + lines.map { "\n" + $0 }.joined()
        return MemorySnapshot(text: body.isEmpty ? "" : header + body, takenAt: now, factIDs: core.facts.map(\.id), lines: lines, aboutYou: core.aboutYou, limit: core.limit)
    }

    /// The facts that came into mind or changed since the note was taken ("+") and those that left it or changed ("-"); nil when the facts are the same. The profile is not compared: `isStale` takes a new note when it changed. O(n).
    public func delta(against core: MemoryCore) -> String? {
        let was = Dictionary(zip(factIDs, lines), uniquingKeysWith: { first, _ in first })
        let now = Dictionary(core.facts.map { ($0.id, "- " + $0.labeled) }, uniquingKeysWith: { first, _ in first })
        let added = core.facts.compactMap { fact in was[fact.id] == now[fact.id] ? nil : "+ " + fact.labeled }
        let gone = zip(factIDs, lines).compactMap { id, line in now[id] == line ? nil : line }
        guard !added.isEmpty || !gone.isEmpty else { return nil }
        return "Memory updated since the note in your instructions (+ now holds, - no longer holds):\n" + (added + gone).joined(separator: "\n")
    }

    /// Whether the note must be taken again: the conversation folded since, the model's limit differs, the profile changed, the person pinned, confirmed, forgot or edited something since, or the update note grew past `deltaLimit`.
    public func isStale(against core: MemoryCore, folds: Int) -> Bool {
        folds != self.folds || limit != core.limit || aboutYou != core.aboutYou || (core.ownerEdited.map { $0 > takenAt } ?? false) || (delta(against: core)?.count ?? 0) > Self.deltaLimit
    }
}
