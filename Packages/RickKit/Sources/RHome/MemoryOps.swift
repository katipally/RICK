import Foundation

/// How far the reflect pass has read: the newest chat message it has handled. Kept in `.reflected` beside the facts.
public struct ReflectMark: Codable, Sendable, Equatable {
    public var createdAt: Date
    public var messageID: String

    public init(createdAt: Date, messageID: String) { (self.createdAt, self.messageID) = (createdAt, messageID) }
}

/// The changes a model proposes to memory after reading what the person wrote, and the check that keeps them honest. Nothing here reads a model or a file: a proposal is accepted only whole,
/// and only when every op quotes the person's own message word for word and the store would take what it writes.
public enum MemoryOps {
    public static let maxOps = 6
    public static let windowMessages = 40
    public static let messageCharacters = MemorySuggestions.maxCharacters
    public static let quoteLength = 8...240
    public static let indexFacts = 40
    public static let indexCharacters = 6_000
    static let archiveReasons: Set<MemoryArchiveReason> = [.superseded, .contradicted, .duplicate]

    /// A chat message of the person's own, as the sessions store holds it.
    public struct Message: Sendable, Equatable {
        public var id: String
        public var text: String
        public var at: Date
        /// An image, file, photo or window came with it, so the words are not all the person's.
        public var hasAttachments: Bool

        public init(id: String, text: String, at: Date, hasAttachments: Bool = false) { (self.id, self.text, self.at, self.hasAttachments) = (id, text, at, hasAttachments) }
    }

    public struct Op: Sendable, Equatable {
        public enum Kind: String, Sendable { case add, archive, lesson }
        public var kind: Kind
        /// The 1-based number of the message the op cites, in the window the model read.
        public var message: Int
        public var quote: String
        /// An add's fact or a lesson's rule.
        public var text = ""
        public var factKind: MemoryKind = .fact
        public var status: MemoryStatus = .stated
        public var on: String?
        public var until: String?
        /// An add's fact it replaces, or the fact an archive removes: an id from the index the model read.
        public var target: String?
        public var reason: MemoryArchiveReason = .superseded

        public init(kind: Kind, message: Int, quote: String, text: String = "", factKind: MemoryKind = .fact, status: MemoryStatus = .stated, on: String? = nil, until: String? = nil, target: String? = nil, reason: MemoryArchiveReason = .superseded) {
            (self.kind, self.message, self.quote, self.text, self.factKind, self.status, self.on, self.until, self.target, self.reason) = (kind, message, quote, text, factKind, status, on, until, target, reason)
        }
    }

    /// The 1-based number of the op that broke a rule, so the log says which.
    public enum Rejection: Error, Equatable {
        case tooMany
        /// Cites no message, or one that is not the person's own words.
        case message(op: Int)
        /// The quote is not in the cited message, or is too short or long.
        case quote(op: Int)
        case secret(op: Int)
        /// Archives or replaces a fact the model was not shown.
        case target(op: Int)
        /// Text or a date the store would refuse, or a reason a model may not give.
        case invalid(op: Int)
    }

    /// An op that passed, with what the store will be asked to write.
    public struct Verified: Sendable, Equatable {
        public var op: Op
        /// The cleaned fact or rule, empty for an archive.
        public var text: String
        public var quote: String
        public var message: Message
        /// Needs the person's yes before it is saved.
        public var sensitive: Bool
    }

    /// Lowercase, without accents, straight quotes, single-spaced: how a quote and a message are compared, never how they are stored.
    public static func fold(_ text: String) -> String { MemoryStore.fold(text).folding(options: .diacriticInsensitive, locale: nil) }

    /// The messages the model reads, each cut to `messageCharacters`: those with words of the person's own, no attachment and nothing that looks like a secret.
    public static func window(_ messages: [Message]) -> [Message] {
        messages.filter { !$0.hasAttachments && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !SecretGuard.looksSecret($0.text) }
            .map { var message = $0; message.text = String(message.text.prefix(messageCharacters)); return message }
    }

    /// The oldest messages of `window` whose words fit `characters`, and at least the first one, so a small model's window shortens the pass instead of failing it. O(window).
    public static func fitting(_ window: [Message], characters: Int) -> [Message] {
        var used = 0, kept: [Message] = []
        for message in window {
            used += message.text.count + 60
            guard kept.isEmpty || used <= characters else { break }
            kept.append(message)
        }
        return kept
    }

    /// Every op or none. `window` is what the model read, in order; `known` the ids of the facts its index listed. O(ops * message length).
    public static func verify(_ ops: [Op], in window: [Message], known: Set<String>) throws -> [Verified] {
        guard ops.count <= maxOps else { throw Rejection.tooMany }
        return try ops.enumerated().map { offset, op in
            let number = offset + 1
            guard window.indices.contains(op.message - 1), !window[op.message - 1].hasAttachments else { throw Rejection.message(op: number) }
            let message = window[op.message - 1]
            let quote = op.quote.trimmingCharacters(in: .whitespacesAndNewlines)
            guard quoteLength.contains(quote.count), fold(message.text).contains(fold(quote)) else { throw Rejection.quote(op: number) }
            guard !SecretGuard.looksSecret(quote) else { throw Rejection.secret(op: number) }
            if let target = op.target, !known.contains(target) { throw Rejection.target(op: number) }
            switch op.kind {
            case .archive:
                guard op.target != nil, archiveReasons.contains(op.reason) else { throw Rejection.target(op: number) }
                return Verified(op: op, text: "", quote: quote, message: message, sensitive: false)
            case .add, .lesson:
                do {
                    let checked = try MemoryStore.checked(fact: op.text, source: quote)
                    _ = (try MemoryStore.checked(date: op.on), try MemoryStore.checked(date: op.until))
                    return Verified(op: op, text: checked.fact, quote: checked.source, message: message, sensitive: op.kind == .add && MemorySuggestions.isSensitive(checked.fact))
                } catch MemoryError.secret { throw Rejection.secret(op: number) } catch { throw Rejection.invalid(op: number) }
            }
        }
    }

    /// The facts the model is shown, from one ranked list per message: round robin down the lists so every message gets its best matches in, then cut at `indexFacts` and `characters`.
    /// A model that runs off this Mac is not shown facts about health, money, law, belief or where the person lives. O(total list length).
    public static func index(from lists: [[MemoryFact]], hidingSensitive: Bool, characters: Int = indexCharacters) -> [MemoryFact] {
        var chosen: [MemoryFact] = [], seen = Set<String>(), used = 0
        for rank in 0..<(lists.map(\.count).max() ?? 0) {
            for list in lists where rank < list.count {
                let fact = list[rank]
                guard chosen.count < indexFacts, !hidingSensitive || !MemorySuggestions.isSensitive(fact.text), seen.insert(fact.id).inserted else { continue }
                let size = entry(fact).count
                guard used + size <= characters else { continue }
                chosen.append(fact)
                used += size
            }
        }
        return chosen
    }

    /// The model's input: today (`now`'s date), the index, and the numbered messages, as JSON, so nothing in a message or a fact can read as an instruction.
    public static func input(now: Date, index: [MemoryFact], window: [Message]) -> String {
        let messages = window.enumerated().map { "{\"m\":\($0.offset + 1),\"at\":\(json($0.element.at.formatted(.iso8601))),\"text\":\(json($0.element.text))}" }
        return "{\"today\":\(json(MemoryStore.day(now))),\"memory\":[" + index.map(entry).joined(separator: ",") + "],\"messages\":[" + messages.joined(separator: ",") + "]}"
    }

    private static func entry(_ fact: MemoryFact) -> String {
        let dates = (fact.on.map { ",\"on\":" + json($0) } ?? "") + (fact.until.map { ",\"until\":" + json($0) } ?? "")
        return "{\"id\":\(json(fact.id)),\"text\":\(json(fact.text)),\"kind\":\"\(fact.kind.rawValue)\",\"status\":\"\(fact.status.rawValue)\"\(dates)}"
    }

    private static func json(_ text: String) -> String {
        (try? String(data: JSONEncoder().encode(text), encoding: .utf8)) ?? "\"\""
    }
}
