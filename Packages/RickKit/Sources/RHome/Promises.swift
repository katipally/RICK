import Foundation

/// Something the person committed to, or a deadline they face, found in a chat, a meeting or on the screen, with the words it rests on and the moment to remind them.
public struct PromiseCandidate: Sendable, Equatable {
    public enum Source: String, Sendable, Equatable { case screen, chat, meeting }

    /// What to do, in a few words.
    public var what: String
    /// The person's own words, or the screen's. A candidate without one is never offered.
    public var quote: String
    public var due: Date
    public var source: Source
    public var confidence: Double
    /// Where it was seen: an app, or a meeting's title. Empty for a chat.
    public var origin: String
    public var frameID: Int64?
    public var chatID: String?
    public var meetingID: String?

    public init(what: String, quote: String, due: Date, source: Source, confidence: Double, origin: String = "", frameID: Int64? = nil, chatID: String? = nil, meetingID: String? = nil) {
        self.what = what; self.quote = quote; self.due = due; self.source = source; self.confidence = confidence
        self.origin = origin; self.frameID = frameID; self.chatID = chatID; self.meetingID = meetingID
    }
}

/// Deciding which commitments are real, grounded and new. Pure.
public enum Promises {
    /// Below this a model's find is not offered.
    public static let minConfidence = 0.6
    /// A reminder due this soon is urgent, so it is not held for a calm moment.
    public static let urgentWithin: TimeInterval = 2 * 3_600
    /// An offer nobody answered is dropped after this, or before the due time when that comes first.
    public static let lifetime: TimeInterval = 24 * 3_600
    private static let sameShare = 0.6
    private static let skipWords: Set<String> = ["the", "and", "for", "that", "this", "with", "will", "you", "your", "from", "have", "has", "had", "need", "needs", "please", "just", "then", "them", "they", "their", "can", "should", "would", "could",
                                                 "tomorrow", "today", "tonight", "morning", "afternoon", "evening", "next", "week", "weekend", "end", "day", "eod", "cob", "noon", "monday", "tuesday", "wednesday", "thursday", "friday",
                                                 "saturday", "sunday", "mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "by", "before", "until", "due", "remind", "reminder"]

    /// The content words of a sentence: lowercase letters and digits, three or more, without filler and time words. O(length).
    public static func words(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 3 && !skipWords.contains($0) })
    }

    /// Whether `quote` really is in `text`, ignoring case, accents and spacing.
    public static func contains(_ quote: String, in text: String) -> Bool {
        let key = normalized(quote)
        return !key.isEmpty && normalized(text).contains(key)
    }

    /// The same commitment: due the same day, with at least 60% of the words in common (shared over all). O(words).
    public static func same(_ a: String, due dueA: Date, _ b: String, due dueB: Date, calendar: Calendar) -> Bool {
        guard calendar.isDate(dueA, inSameDayAs: dueB) else { return false }
        let (x, y) = (words(a), words(b))
        guard !x.isEmpty, !y.isEmpty else { return normalized(a) == normalized(b) }
        return Double(x.intersection(y).count) / Double(x.union(y).count) >= sameShare
    }

    /// One candidate per commitment, the first of each kept, so what a source offered earlier wins. Only grounded ones with a future time count. O(n^2) for the few n found at once.
    public static func unique(_ found: [PromiseCandidate], now: Date, calendar: Calendar) -> [PromiseCandidate] {
        var kept: [PromiseCandidate] = []
        for item in found where isOfferable(item, now: now) && !kept.contains(where: { same($0.what, due: $0.due, item.what, due: item.due, calendar: calendar) }) { kept.append(item) }
        return kept
    }

    /// Grounded (has a quote and a sentence), still ahead, and sure enough.
    public static func isOfferable(_ item: PromiseCandidate, now: Date) -> Bool {
        !item.what.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !item.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && item.due > now && item.confidence >= minConfidence
    }

    /// A stable id for the same commitment, so the engine's 24 hour memory sees a repeat: the day and the sorted content words.
    public static func id(_ item: PromiseCandidate, calendar: Calendar) -> String {
        let day = calendar.dateComponents([.year, .month, .day], from: item.due)
        let key = words(item.what).sorted().joined(separator: " ")
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in "\(day.year ?? 0)-\(day.month ?? 0)-\(day.day ?? 0)|\(key)".utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return "promise." + String(hash, radix: 16)
    }

    /// Urgent only when due within `urgentWithin`.
    public static func urgency(due: Date, now: Date) -> Suggestion.Urgency { due.timeIntervalSince(now) <= urgentWithin ? .urgent : .normal }

    /// Always before the due time and ahead of `now`: up to five minutes early, never more than half the wait, and never later than `lifetime`.
    public static func expiry(due: Date, now: Date) -> Date {
        let wait = due.timeIntervalSince(now)
        return now.addingTimeInterval(min(wait - min(300, wait / 2), lifetime))
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
}
