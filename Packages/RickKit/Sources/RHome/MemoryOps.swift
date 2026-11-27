import Foundation

/// How far the reflect pass has read: the newest chat message it has handled. Kept in `.reflected` beside the facts.
public struct ReflectMark: Codable, Sendable, Equatable {
    public var createdAt: Date
    public var messageID: String

    public init(createdAt: Date, messageID: String) { (self.createdAt, self.messageID) = (createdAt, messageID) }
}

/// The changes a model proposes to memory after reading what the person wrote and Rick's reply before it: add, update, merge, archive or lesson. Nothing here reads a model or a file:
/// a proposal is accepted only whole, and only when every op but a merge quotes the person's own message word for word, a lesson also rests on that reply, and the store would take what it writes.
public enum MemoryOps {
    public static let maxOps = 6
    public static let windowMessages = 40
    public static let messageCharacters = MemorySuggestions.maxCharacters
    public static let quoteLength = 8...240
    public static let indexFacts = 40
    public static let indexCharacters = 6_000
    public static let priorCharacters = 400
    public static let indexLessons = 10
    /// A message with more than this many line breaks, or longer than `messageCharacters`, is taken as pasted and left out whole.
    public static let pasteLines = 4
    static let archiveReasons: Set<MemoryArchiveReason> = [.superseded, .contradicted, .duplicate]

    /// A chat message of the person's own, as the sessions store holds it.
    public struct Message: Sendable, Equatable {
        public var id: String
        public var text: String
        public var at: Date
        /// An image, file, photo or window came with it, so the words are not all the person's.
        public var hasAttachments: Bool
        public var surface = "notch"
        public var prior: Prior? = nil
        /// The reply before it read outside content, or followed one that did in the same chat, so the model is told "withheld".
        public var priorWithheld = false

        /// Rick's reply just before the message, as the model is shown it.
        public struct Prior: Sendable, Equatable {
            /// At most `priorCharacters`, first and last halves joined by " … ".
            public var text: String
            /// `complete`, `stopped` or `failed`.
            public var end: String
            /// Such as "calendar add: done; mail send: denied", at most 8, no arguments past the action word.
            public var tools: String

            public init(text: String, end: String, tools: String) {
                let half = (MemoryOps.priorCharacters - 3) / 2
                self.text = text.count > MemoryOps.priorCharacters ? String(text.prefix(half)) + " … " + String(text.suffix(half)) : text
                (self.end, self.tools) = (end, tools)
            }
        }

        public init(id: String, text: String, at: Date, hasAttachments: Bool = false, surface: String = "notch", prior: Prior? = nil, priorWithheld: Bool = false) {
            (self.id, self.text, self.at, self.hasAttachments) = (id, text, at, hasAttachments)
            (self.surface, self.prior, self.priorWithheld) = (surface, prior, priorWithheld)
        }
    }

    public struct Op: Sendable, Equatable {
        public enum Kind: String, Sendable { case add, update, merge, archive, lesson }
        public var kind: Kind
        /// The 1-based number of the message the op cites, in the window the model read; 0 for a merge that cites none.
        public var message: Int
        public var quote: String
        /// An add's, update's or merge's fact, or a lesson's rule.
        public var text = ""
        public var factKind: MemoryKind = .fact
        public var status: MemoryStatus = .stated
        public var on: String?
        public var until: String?
        /// The fact an add replaces, an update rewrites, a merge keeps or an archive removes: an id from the index the model read. For a lesson, the lesson it replaces.
        public var target: String?
        public var reason: MemoryArchiveReason = .superseded
        /// A lesson's words copied from the cited message's prior, or empty.
        public var did = ""
        /// merge: the second fact id.
        public var other: String?

        public init(kind: Kind, message: Int, quote: String, text: String = "", factKind: MemoryKind = .fact, status: MemoryStatus = .stated, on: String? = nil, until: String? = nil, target: String? = nil, reason: MemoryArchiveReason = .superseded,
                    did: String = "", other: String? = nil) {
            (self.kind, self.message, self.quote, self.text, self.factKind, self.status, self.on, self.until, self.target, self.reason) = (kind, message, quote, text, factKind, status, on, until, target, reason)
            (self.did, self.other) = (did, other)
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
        /// A lesson not tied to a shown prior.
        case lesson(op: Int)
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
        /// A lesson's words from the prior; "" when none.
        public var did: String
    }

    /// Lowercase, without accents, straight quotes, single-spaced: how a quote and a message are compared, never how they are stored.
    public static func fold(_ text: String) -> String { MemoryStore.fold(text).folding(options: .diacriticInsensitive, locale: nil) }

    /// The messages the model reads: those with words of the person's own, no attachment, nothing that looks like a secret, and not pasted (longer than `messageCharacters`
    /// or more than `pasteLines` line breaks), which is left out whole rather than cut.
    public static func window(_ messages: [Message]) -> [Message] {
        messages.filter {
            !$0.hasAttachments && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !SecretGuard.looksSecret($0.text)
                && $0.text.count <= messageCharacters && $0.text.filter(\.isNewline).count <= pasteLines
        }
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

    /// Every op or none. `window` is what the model read, in order; `known` the facts its index listed, by id; `lessons` the ids of the lessons it was shown.
    /// A merge may cite no message (m 0, empty quote) and must be grounded in the two facts it joins; a lesson needs a shown prior and either words of it in `did` or a prior that did not complete.
    /// O(ops * message length).
    public static func verify(_ ops: [Op], in window: [Message], known: [String: MemoryFact], lessons: Set<String>) throws -> [Verified] {
        guard ops.count <= maxOps else { throw Rejection.tooMany }
        return try ops.enumerated().map { offset, op in
            let number = offset + 1
            let quote = op.quote.trimmingCharacters(in: .whitespacesAndNewlines)
            let message: Message
            if op.kind == .merge && op.message == 0 {
                guard quote.isEmpty else { throw Rejection.quote(op: number) }
                message = Message(id: "", text: "", at: .distantPast, surface: "")
            } else {
                guard window.indices.contains(op.message - 1), !window[op.message - 1].hasAttachments else { throw Rejection.message(op: number) }
                message = window[op.message - 1]
                guard quoteLength.contains(quote.count), fold(message.text).contains(fold(quote)) else { throw Rejection.quote(op: number) }
                guard !SecretGuard.looksSecret(quote) else { throw Rejection.secret(op: number) }
            }
            if let target = op.target, !(op.kind == .lesson ? lessons.contains(target) : known[target] != nil) { throw Rejection.target(op: number) }
            var did = ""
            switch op.kind {
            case .archive:
                guard op.target != nil, archiveReasons.contains(op.reason) else { throw Rejection.target(op: number) }
                return Verified(op: op, text: "", quote: quote, message: message, sensitive: false, did: "")
            case .update:
                guard op.target != nil else { throw Rejection.target(op: number) }
            case .merge:
                guard let target = op.target.flatMap({ known[$0] }), let other = op.other.flatMap({ known[$0] }), target.id != other.id else { throw Rejection.target(op: number) }
                guard MemorySuggestions.isGrounded(op.text, in: target.text + " " + other.text) else { throw Rejection.invalid(op: number) }
            case .lesson:
                guard let prior = message.prior, !message.priorWithheld else { throw Rejection.lesson(op: number) }
                did = op.did.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !SecretGuard.looksSecret(did) else { throw Rejection.secret(op: number) }
                guard did.isEmpty ? prior.end != "complete" : quoteLength.contains(did.count) && fold(prior.text).contains(fold(did)) else { throw Rejection.lesson(op: number) }
            case .add: break
            }
            do {
                let checked = try MemoryStore.checked(fact: op.text, source: quote.isEmpty ? op.text : quote)
                _ = (try MemoryStore.checked(date: op.on), try MemoryStore.checked(date: op.until))
                return Verified(op: op, text: checked.fact, quote: quote.isEmpty ? "" : checked.source, message: message,
                                sensitive: op.kind != .lesson && MemorySuggestions.isSensitive(checked.fact), did: did)
            } catch MemoryError.secret { throw Rejection.secret(op: number) } catch { throw Rejection.invalid(op: number) }
        }
    }

    /// The facts (or lessons) the model is shown, from one ranked list per message: round robin down the lists so every message gets its best matches in, then cut at `limit` and `characters`.
    /// A model that runs off this Mac is not shown facts about health, money, law, belief or where the person lives. O(total list length).
    public static func index(from lists: [[MemoryFact]], hidingSensitive: Bool, characters: Int = indexCharacters, limit: Int = indexFacts) -> [MemoryFact] {
        var chosen: [MemoryFact] = [], seen = Set<String>(), used = 0
        for rank in 0..<(lists.map(\.count).max() ?? 0) {
            for list in lists where rank < list.count {
                let fact = list[rank]
                guard chosen.count < limit, !hidingSensitive || !MemorySuggestions.isSensitive(fact.text), seen.insert(fact.id).inserted else { continue }
                let size = entry(fact).count
                guard used + size <= characters else { continue }
                chosen.append(fact)
                used += size
            }
        }
        return chosen
    }

    /// The model's input: today (`now`'s date), the index, the lessons, and the numbered messages with Rick's reply before each, as JSON, so nothing in a message, reply or fact can read as an instruction.
    public static func input(now: Date, index: [MemoryFact], lessons: [MemoryFact], window: [Message]) -> String {
        let messages = window.enumerated().map { offset, message in
            let prior = message.priorWithheld ? ",\"prior\":\"withheld\""
                : message.prior.map { ",\"prior\":{\"text\":\(json($0.text)),\"end\":\(json($0.end)),\"tools\":\(json($0.tools))}" } ?? ""
            return "{\"m\":\(offset + 1),\"at\":\(json(message.at.formatted(.iso8601))),\"text\":\(json(message.text))\(prior)}"
        }
        let kept = lessons.map { "{\"id\":\(json($0.id)),\"text\":\(json($0.text))}" }
        return "{\"today\":\(json(MemoryStore.day(now))),\"memory\":[" + index.map(entry).joined(separator: ",") + "],\"lessons\":[" + kept.joined(separator: ",")
            + "],\"messages\":[" + messages.joined(separator: ",") + "]}"
    }

    private static func entry(_ fact: MemoryFact) -> String {
        let dates = (fact.on.map { ",\"on\":" + json($0) } ?? "") + (fact.until.map { ",\"until\":" + json($0) } ?? "")
        return "{\"id\":\(json(fact.id)),\"text\":\(json(fact.text)),\"kind\":\"\(fact.kind.rawValue)\",\"status\":\"\(fact.status.rawValue)\"\(dates)}"
    }

    private static func json(_ text: String) -> String {
        (try? String(data: JSONEncoder().encode(text), encoding: .utf8)) ?? "\"\""
    }
}
