import Foundation

/// Finds the messages where the person corrects Rick or says how it should behave next time, so a lesson can be kept.
/// A pattern check runs first and decides whether a model is worth asking; a lesson a model writes must rest on the person's own words.
public enum Lessons {
    public static let maxCharacters = 600
    public static let folderName = "lessons"

    private static let cue = NSRegularExpression.constant(#"(?i)(?:^|[.!?]\s+)(?:no|nope|wrong|not that|actually)\b[,.!\s]|\bthat'?s (?:not|wrong)\b|\bi (?:meant|said)\b|\b(?:don'?t|do not|stop|never)\s+\w+|\bnext time\b|\bfrom now on\b|\binstead of\b|\byou should(?:'ve| have)\b|\bthat'?s not what\b|\b(?:undo|revert) (?:that|it)\b"#)

    /// Whether the words could be a correction. Cheap, and decides whether a model is worth waking.
    public static func mayCorrect(_ words: String) -> Bool {
        let words = words.replacingOccurrences(of: "\u{2019}", with: "'")
        return words.count <= maxCharacters && !SecretGuard.looksSecret(words) && cue.hasMatch(in: words)
    }

    /// The lesson and the user's words as its source, when the store would accept it, it rests on those words and it is not about a sensitive subject.
    public static func vet(_ lesson: String, from words: String) -> (lesson: String, source: String)? {
        guard !MemorySuggestions.isSensitive(lesson), MemorySuggestions.isGrounded(lesson, in: words),
              let checked = try? MemoryStore.checked(fact: lesson, source: words) else { return nil }
        return (checked.fact, checked.source)
    }
}
