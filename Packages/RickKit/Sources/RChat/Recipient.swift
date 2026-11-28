import Foundation

/// How a mail or message recipient is read, shared by the tools that send to it and the trust ledger that checks it, so what is checked is exactly what is sent.
public enum Recipient {
    static var email: Regex<Substring> { /[\p{L}\p{N}._%+\-']+@[\p{L}\p{N}\-]+(?:\.[\p{L}\p{N}\-]+)*\.\p{L}{2,}/ }

    /// The address in `a@b.com`, `<a@b.com>` or `Name <a@b.com>`, as written. Nil for anything else, such as a name, two addresses in one entry or a display name that holds an address.
    public static func address(_ entry: String) -> String? {
        var text = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix(">"), text.filter({ $0 == "<" }).count == 1, let open = text.firstIndex(of: "<") {
            guard !text[..<open].contains("@") else { return nil }
            text = String(text[text.index(after: open)..<text.index(before: text.endIndex)])
        }
        return text.wholeMatch(of: email) == nil ? nil : text
    }

    /// The entries of a recipient field: split at commas, semicolons and line breaks, and at spaces between bare addresses. O(length).
    public static func entries(_ list: String) -> [String] {
        list.split(whereSeparator: { ",;\n".contains($0) }).flatMap { $0.contains("<") ? [String($0)] : $0.split(whereSeparator: \.isWhitespace).map(String.init) }
    }

    /// A phone number of 7 or more digits written with only digits, spaces and `+-().`, as its digits with any leading `+`.
    public static func phone(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.allSatisfy({ $0.isNumber || " +-().".contains($0) }), text.filter(\.isNumber).count >= 7 else { return nil }
        return text.filter { $0.isNumber || $0 == "+" }
    }

    /// The form two spellings of one address share.
    static func fold(_ text: String) -> String { text.precomposedStringWithCanonicalMapping.lowercased() }
}

/// What a task started by a turn may send to, carried from the turn that started it. A brief is the model's text, so it never adds to this.
public struct TrustSeed: Codable, Sendable {
    /// The ledger keys the starting turn trusted, the exact links it vouched for, and `outside` when outside content was in its context.
    public var keys: Set<String>
    /// The person's own words, which the task learns as it would from a message.
    public var words: String
    public init(keys: Set<String>, words: String) { self.keys = keys; self.words = words }

    /// The keys of the turn whose tool call is running, so a task or crew it starts can begin from them.
    @TaskLocal public static var current: Set<String> = []

    /// The key that carries the starting turn's taint, so a task it starts cannot act on what a page said under "Let Rick act freely".
    /// It rides in `keys` so every path that hands keys on (tasks, crews, restarts from the notice line) carries it with no change of its own.
    static let outside = "t:outside"

    /// Whether the turn running this tool call has outside content in its context (`current` holds `outside`).
    public static var isOutsideInContext: Bool { current.contains(outside) }

    /// The key for outside content a message brought in itself, with no tool step: an attached file, quoted or forwarded text, a picture, screen text.
    /// It stays apart from `outside` because the glance and the front window line ride ordinary screen turns, and tainting those would end "Let Rick act freely" for most of them; only memory writes read it.
    static let brought = "t:brought"

    /// Whether outside content reached the running turn's context by any route, so a memory write always asks.
    public static var isAnyOutsideInContext: Bool { current.contains(outside) || current.contains(brought) }

    static let notice = "Trusted at start: "
    /// The task's notice, which a restart reads back.
    public var line: String { Self.notice + String(decoding: (try? JSONEncoder().encode(self)) ?? Data(), as: UTF8.self) }
    public init?(line: String) {
        guard line.hasPrefix(Self.notice), let seed = try? JSONDecoder().decode(Self.self, from: Data(line.dropFirst(Self.notice.count).utf8)) else { return nil }
        self = seed
    }
}
