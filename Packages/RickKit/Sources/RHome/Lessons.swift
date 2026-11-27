import Foundation

/// A rule Rick keeps from a correction the person made or from how they said it should behave next time. A lesson a model writes must rest on the person's own words,
/// and on what Rick did that they corrected (`did`), when that is known.
public enum Lessons {
    public static let folderName = "lessons"
    /// At most this many lessons, in at most `perTurnCharacters`, ride one turn.
    public static let perTurn = 3
    public static let perTurnCharacters = 600

    /// The lesson and the user's words as its source, when the store would accept it, it rests on those words and it is not about a sensitive subject.
    /// `did` comes back clipped to 240 characters, or nil when it is empty, looks secret or is sensitive.
    public static func vet(_ lesson: String, from words: String, did: String = "") -> (lesson: String, source: String, did: String?)? {
        guard !MemorySuggestions.isSensitive(lesson), MemorySuggestions.isGrounded(lesson, in: words),
              let checked = try? MemoryStore.checked(fact: lesson, source: words) else { return nil }
        let did = did.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let kept = did.isEmpty || SecretGuard.looksSecret(MemorySuggestions.plain(did)) || MemorySuggestions.isSensitive(did) ? nil : did.clipped(characters: MemoryStore.maxSourceCharacters)
        return (checked.fact, checked.source, kept)
    }
}
