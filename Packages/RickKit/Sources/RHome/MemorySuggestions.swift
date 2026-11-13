import Foundation
import NaturalLanguage

/// A durable fact worth offering to remember, with the user's own sentence that supports it.
public struct MemorySuggestion: Sendable, Equatable, Identifiable {
    public let id = UUID()
    public let fact: String
    public let source: String
}

/// Finds durable facts the user stated about themselves, to offer for saving. It reads only the user's own words, never a tool result, a page or the screen,
/// and every fact it returns has passed `MemoryStore.checked`. Nothing is saved here: the person approves each one first.
public enum MemorySuggestions {
    public static let limit = 3
    /// Longer messages are cut here before anything reads them.
    public static let maxCharacters = 1_200
    static let groundedShare = 0.6
    static let knownShare = 0.75

    private static let personalCue = NSRegularExpression.constant(#"(?i)\b(?:i|i'm|i’m|i've|i’ve|i'd|i’d|my|mine|me|we|our)\b"#)
    /// A sentence that states something lasting about the person: whose it is, and a verb or noun that does not change by the hour.
    private static let durableShapes = [
        #"^(?:my|our)\s+[\w' -]{1,40}?\s+(?:is|are|was|were|has|have)\b"#,
        #"^(?:my name is|call me|i go by)\b"#,
        #"^i(?:'m| am)\s+(?:a|an|allergic|vegetarian|vegan|from|based|left-handed|right-handed|learning|studying|working)\b"#,
        #"^i\s+(?:live|work|study|grew up|was born|moved|speak|drive|own|have|prefer|usually|always|never|like|love|hate|use|commute)\b"#
    ].map { NSRegularExpression.constant($0, options: .caseInsensitive) }
    /// Health, money, legal, belief, home location, and private details of other people: a fact like this is never saved without asking, however it was found.
    private static let sensitiveShape = NSRegularExpression.constant(#"(?i)\b(?:health|medical|medication|medicine|prescri\w*|diagnos\w*|therap\w*|psychiatr\w*|depress\w*|anxi\w*|allerg\w*|cancer|diabet\w*|pregnan\w*|surgery|disabilit\w*|illness|disease|disorder|hiv|salary|income|debt|loan|mortgage|bank|credit|taxes|savings|net worth|lawsuit|lawyer|attorney|court|divorc\w*|custody|arrest\w*|convict\w*|visa|immigra\w*|religio\w*|politic\w*|sexual\w*|gay|lesbian|address|apartment|zip ?code|postcode|ssn|passport|birthday|born|phone|email)\b|\blives? (?:at|in|near)\b|\bhome is\b|\$\s?\d|\b\d{1,5}\s+\w+\s+(?:street|st|avenue|ave|road|rd|lane|ln|drive|dr|blvd)\b"#)
    private static let askedAboutMemory = ["remember", "forget", "memory"]
    private static let fillers: Set<String> = ["the", "user", "users", "said", "that", "this", "with", "from", "have", "they", "their", "which", "also"]

    /// Whether the words say anything in the first person. Cheap, and decides whether a model is worth waking.
    public static func mayState(_ words: String) -> Bool {
        let words = String(words.prefix(maxCharacters))
        return !askedAbout(words) && !SecretGuard.looksSecret(words) && personalCue.hasMatch(in: words)
    }

    /// Whether saving this fact needs the person's say, because it touches a category that is not low-stakes. O(length).
    public static func isSensitive(_ fact: String) -> Bool { sensitiveShape.hasMatch(in: fact) }

    /// Facts found by pattern alone, for when no model can read the words. Each quotes the user's sentence.
    public static func heuristic(from words: String) -> [String] {
        sentences(in: words).filter { sentence in
            !sentence.hasSuffix("?") && (3...40).contains(sentence.split(whereSeparator: \.isWhitespace).count)
                && durableShapes.contains { $0.hasMatch(in: normalized(sentence)) }
        }.map { "The user said: “\($0.trimmingCharacters(in: CharacterSet(charactersIn: ".!")))”" }
    }

    /// The facts the store would accept that rest on `words`, are not already known, and are not repeated: at most `limit`.
    /// A fact that shares too few words with the user's message is dropped, since a model may write what nobody said. O(F * W) for F facts and W words.
    public static func vet(_ facts: [String], from words: String, known: [MemoryFact]) -> [MemorySuggestion] {
        let words = String(words.prefix(maxCharacters))
        guard mayState(words) else { return [] }
        let said = Set(contentWords(words).map(stem))
        let sentences = sentences(in: words)
        var seen = Set(known.map { key($0.text) })
        var kept: [MemorySuggestion] = []
        for candidate in facts where kept.count < limit {
            let support = contentWords(candidate)
            guard !support.isEmpty, Double(support.filter { said.contains(stem($0)) }.count) / Double(support.count) >= groundedShare else { continue }
            let evidence = sentences.max { overlap($0, support) < overlap($1, support) } ?? words
            guard let checked = try? MemoryStore.checked(fact: candidate, source: evidence), seen.insert(key(checked.fact)).inserted else { continue }
            kept.append(MemorySuggestion(fact: checked.fact, source: checked.source))
        }
        return kept
    }

    /// Whether at least `groundedShare` of the fact's content words appear in `words`, so a model's rewrite cannot say what the text did not.
    public static func isGrounded(_ fact: String, in words: String) -> Bool {
        share(of: fact, in: words) >= groundedShare
    }

    /// Whether one of `facts` already says this: at least `knownShare` of its content words appear in that fact. O(F * W).
    public static func isKnown(_ fact: String, among facts: [MemoryFact]) -> Bool {
        let candidate = key(fact)
        return facts.contains { key($0.text) == candidate || share(of: fact, in: $0.text) >= knownShare }
    }

    /// The fraction of `fact`'s content words found in `words`; 0 when it has none.
    private static func share(of fact: String, in words: String) -> Double {
        let support = contentWords(fact)
        let said = Set(contentWords(words).map(stem))
        return support.isEmpty ? 0 : Double(support.filter { said.contains(stem($0)) }.count) / Double(support.count)
    }

    private static func askedAbout(_ words: String) -> Bool { askedAboutMemory.contains { words.localizedCaseInsensitiveContains($0) } }

    private static func sentences(in words: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = words
        return tokenizer.tokens(for: words.startIndex..<words.endIndex).map { String(words[$0]).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func normalized(_ sentence: String) -> String { sentence.replacingOccurrences(of: "’", with: "'") }

    private static func contentWords(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count >= 3 && !fillers.contains($0) }
    }

    /// Plurals and endings differ between a message and its rewrite, so the first five letters stand for the word.
    private static func stem(_ word: String) -> String { String(word.prefix(5)) }

    private static func overlap(_ sentence: String, _ support: [String]) -> Int {
        let words = Set(contentWords(sentence).map(stem))
        return support.filter { words.contains(stem($0)) }.count
    }

    private static func key(_ text: String) -> String { String(text.lowercased().filter { $0.isLetter || $0.isNumber }) }
}
