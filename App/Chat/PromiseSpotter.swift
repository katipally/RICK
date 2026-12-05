import Foundation
import FoundationModels
import RChat
import RHome

@Generable
private struct StatedCommitments {
    @Guide(description: "Things the user said they will do, or asked to be reminded of, each with a time. Empty when there are none.", .maximumCount(3))
    var commitments: [StatedCommitment]
}

@Generable
private struct StatedCommitment {
    @Guide(description: "What the user will do, as a short instruction such as Send the deck to Sam.")
    var task: String
    @Guide(description: "The words the user used for when, copied exactly, such as by Friday or tomorrow at 3pm.")
    var when: String
    @Guide(description: "The user's own sentence, copied exactly.")
    var quote: String
}

/// Finds commitments in the person's own words in a chat: "I'll send it by Friday", "remind me tomorrow to call". It reads only what they typed or said, never a reply or a tool result, and only
/// the selected model (or patterns, when none can answer). A find needs a time, which is read by `PromiseTime`.
enum PromiseSpotter {
    struct Found: Equatable {
        var task: String
        var when: String
        var quote: String
    }

    static let maxCharacters = 1_200
    static let modelConfidence = 0.75, patternConfidence = 0.7
    private static let cue = NSRegularExpression.constant(#"(?i)\b(?:i['’]ll|i will|i['’]m going to|i am going to|i need to|i have to|i must|i should|remind me(?: to)?|don['’]t (?:let me )?forget(?: to)?)\s+"#)
    private static let leadingTime = NSRegularExpression.constant(#"(?i)^(?:in\s+\d{1,3}\s*(?:minute|min|hour|hr|day|week)s?|tomorrow|tonight|today|(?:at\s+)?\d{1,2}(?::\d{2})?\s*(?:am|pm))\s*,?\s*(?:to\s+)?"#)
    private static let instructions = """
        Read what the user wrote and list what they said they will do, or asked to be reminded of, that has a time such as a day, a date or an hour. \
        Copy the time words and the user's sentence exactly. Skip questions, things other people will do, wishes, and anything without a time. \
        Never include passwords, keys, card numbers or other secrets. List nothing when there is nothing.
        """

    /// Whether the words say something is to be done at a time, cheaply, before any model wakes. O(length).
    static func mayCommit(_ words: String, now: Date, calendar: Calendar) -> Bool {
        let words = String(words.prefix(maxCharacters))
        return cue.hasMatch(in: words) && !SecretGuard.looksSecret(words) && PromiseTime.when(in: words, now: now, calendar: calendar) != nil
    }

    /// Commitments found by pattern alone: a sentence in the first person that says what and when. Each quotes the person's sentence.
    static func heuristic(from words: String, now: Date, calendar: Calendar) -> [Found] {
        String(words.prefix(maxCharacters)).split(whereSeparator: { ".!?\n".contains($0) }).compactMap { sentence in
            let text = sentence.trimmingCharacters(in: .whitespaces)
            guard let match = cue.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let end = Range(match.range, in: text)?.upperBound,
                  PromiseTime.when(in: text, now: now, calendar: calendar) != nil else { return nil }
            var task = text[end...].trimmingCharacters(in: .whitespaces)
            if let lead = leadingTime.firstMatch(in: task, range: NSRange(task.startIndex..., in: task)), let range = Range(lead.range, in: task) { task = String(task[range.upperBound...]) }
            return task.isEmpty ? nil : Found(task: task.prefix(1).uppercased() + task.dropFirst(), when: "", quote: text)
        }.prefix(3).map { $0 }
    }

    /// Nil when no model is selected, the background budget is spent, a billed model is offline, or it cannot answer now, so the caller falls back to patterns. An empty list means the model found nothing.
    static func extract(from words: String) async -> [Found]? {
        guard let backend = try? await SideModel.admit() else { return nil }
        let session = LanguageModelSession(model: backend.model, instructions: instructions)
        let prompt = String(words.prefix(maxCharacters))
        do {
            let found = try await session.respond(to: prompt, generating: StatedCommitments.self, options: backend.options(maximumResponseTokens: 300)).content
            await SideModel.spent(session, metered: backend.metered, characters: instructions.count + prompt.count + found.commitments.reduce(0) { $0 + $1.task.count + $1.when.count + $1.quote.count })
            return found.commitments.map { Found(task: $0.task, when: $0.when, quote: $0.quote) }
        } catch { SideModel.failed(error, on: backend); return nil }
    }

    /// What survives checking against the words: the quote is really there, the task rests on them, nothing looks like a secret and the time is one `PromiseTime` can read. O(F * length).
    static func candidates(_ found: [Found], from words: String, chatID: String?, source: PromiseCandidate.Source = .chat, confidence: Double, now: Date, calendar: Calendar) -> [PromiseCandidate] {
        let words = String(words.prefix(maxCharacters))
        return found.compactMap { item in
            let task = item.task.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !task.isEmpty, Promises.contains(item.quote, in: words), MemorySuggestions.isGrounded(task, in: words), !SecretGuard.looksSecret(task + " " + item.quote),
                  let due = PromiseTime.when(in: item.when, now: now, calendar: calendar) ?? PromiseTime.when(in: item.quote, now: now, calendar: calendar) else { return nil }
            return PromiseCandidate(what: task, quote: item.quote.trimmingCharacters(in: .whitespacesAndNewlines), due: due, source: source, confidence: confidence, chatID: chatID)
        }
    }
}
