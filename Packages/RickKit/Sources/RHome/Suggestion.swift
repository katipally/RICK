import Foundation

/// Something Rick might tell the person unprompted. Producers build one and hand it to `ProactiveCenter.submit`, which alone decides whether, when and how it is shown.
public struct Suggestion: Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case reminder, promise, followUp, memory, sideChat, watch, attention, other

        /// Proactive history written before watches calls this kind `routine`.
        public init(from decoder: any Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            guard let kind = Kind(rawValue: raw == "routine" ? Kind.watch.rawValue : raw) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown suggestion kind \(raw)."))
            }
            self = kind
        }
    }
    public enum Urgency: Int, Codable, Sendable, Comparable {
        case low, normal, urgent
        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }
    /// `needsYou` asks for an answer and may interrupt; `fyi` informs and waits for "brief me" unless it is urgent.
    public enum Audience: String, Codable, Sendable { case needsYou, fyi }

    public struct Links: Codable, Sendable, Equatable {
        public var chatId: String?
        public var taskId: String?
        public var reminderId: String?
        public init(chatId: String? = nil, taskId: String? = nil, reminderId: String? = nil) {
            self.chatId = chatId; self.taskId = taskId; self.reminderId = reminderId
        }
    }

    public struct Action: Codable, Sendable, Equatable, Identifiable {
        public enum Role: String, Codable, Sendable { case primary, secondary, dismiss }
        public var id: String
        public var label: String
        public var role: Role
        /// A row button in a card that leaves the card open after it runs; every other action ends the suggestion.
        public var keepsOpen: Bool
        public init(id: String, label: String, role: Role = .secondary, keepsOpen: Bool = false) {
            self.id = id; self.label = label; self.role = role; self.keepsOpen = keepsOpen
        }
    }

    /// The same key as another suggestion means the same thing: it is shown once, then refreshed in place while it waits.
    public var id: String
    public var kind: Kind
    public var urgency: Urgency
    /// 0...1, how sure the producer is that this is worth saying.
    public var confidence: Double
    public var title: String
    public var detail: String?
    public var links: Links
    /// Past this the suggestion is dropped wherever it waits. Nil lets it live until answered.
    public var expires: Date?
    public var audience: Audience
    /// Offered in order; "Not now" and "Never for this" are added by the card itself.
    public var actions: [Action]
    /// What "Never for this" also blocks besides `id`, such as "promise:alex". Nil blocks only `id`.
    public var pattern: String?
    /// Rich content for the card. Nil shows `detail`.
    public var card: SuggestionCard?

    public init(id: String, kind: Kind = .other, urgency: Urgency = .normal, confidence: Double = 0.8, title: String, detail: String? = nil,
                links: Links = Links(), expires: Date? = nil, audience: Audience = .needsYou, actions: [Action] = [], pattern: String? = nil,
                card: SuggestionCard? = nil) {
        self.id = id; self.kind = kind; self.urgency = urgency; self.confidence = min(max(confidence, 0), 1); self.title = title; self.detail = detail
        self.links = links; self.expires = expires; self.audience = audience; self.actions = actions; self.pattern = pattern; self.card = card
    }

    public var primary: Action? { actions.first { $0.role == .primary } }
}

/// A card's body: sections of rows, each row with its own buttons. Built by a producer, drawn by the notch.
public struct SuggestionCard: Sendable, Equatable {
    public struct Row: Sendable, Equatable, Identifiable {
        public var id: String
        public var title: String
        public var detail: String?
        public var symbol: String?
        public var actions: [Suggestion.Action]
        public init(id: String, title: String, detail: String? = nil, symbol: String? = nil, actions: [Suggestion.Action] = []) {
            self.id = id; self.title = title; self.detail = detail; self.symbol = symbol; self.actions = actions
        }
    }

    public struct Section: Sendable, Equatable, Identifiable {
        public var id: String
        public var title: String?
        public var rows: [Row]
        public init(id: String, title: String? = nil, rows: [Row]) { self.id = id; self.title = title; self.rows = rows }
    }

    public var sections: [Section]
    public init(sections: [Section]) { self.sections = sections }
    public var isEmpty: Bool { sections.allSatisfy(\.rows.isEmpty) }
}
