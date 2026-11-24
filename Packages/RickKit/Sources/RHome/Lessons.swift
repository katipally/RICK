import Foundation

/// A rule Rick keeps from a correction the person made or from how they said it should behave next time. A lesson a model writes must rest on the person's own words.
public enum Lessons {
    public static let folderName = "lessons"

    /// The lesson and the user's words as its source, when the store would accept it, it rests on those words and it is not about a sensitive subject.
    public static func vet(_ lesson: String, from words: String) -> (lesson: String, source: String)? {
        guard !MemorySuggestions.isSensitive(lesson), MemorySuggestions.isGrounded(lesson, in: words),
              let checked = try? MemoryStore.checked(fact: lesson, source: words) else { return nil }
        return (checked.fact, checked.source)
    }
}
