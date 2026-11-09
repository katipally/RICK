import Foundation
import RStore

/// What one banner says about reminders that came due.
struct ReminderNotice: Equatable {
    let title: String
    let body: String
    /// Set for a banner about one reminder; nil for a roll-up.
    let reminderID: String?
}

enum ReminderNotices {
    /// More than this many due at once, as after a sleep, become one banner instead of a burst.
    static let separately = 3
    private static let titleLimit = 100, bodyLimit = 200

    /// One notice per reminder, or a single roll-up when many came due together. A reminder later than `Reminder.grace` after its time says when it was due.
    /// O(due).
    static func make(_ due: [Reminder], at now: Date, calendar: Calendar = .current) -> [ReminderNotice] {
        guard !due.isEmpty else { return [] }
        if due.count > separately {
            let names = due.prefix(separately).map { clip($0.title, 40) }.joined(separator: ", ")
            return [ReminderNotice(title: String(localized: "\(due.count) reminders came due"), body: String(localized: "\(names) and \(due.count - separately) more"), reminderID: nil)]
        }
        return due.map { reminder in
            var parts: [String] = []
            if now.timeIntervalSince(reminder.dueAt) > Reminder.grace { parts.append(String(localized: "Missed at \(reminder.dueAt.formatted(date: .omitted, time: .shortened))")) }
            if !reminder.why.isEmpty { parts.append(clip(reminder.why, bodyLimit)) }
            return ReminderNotice(title: clip(reminder.title, titleLimit), body: parts.isEmpty ? String(localized: "Due now") : parts.joined(separator: ". "), reminderID: reminder.id)
        }
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }
}
