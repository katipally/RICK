import Foundation
import RHome
import RStore

/// What one banner says about reminders that came due. A reminder is a routine whose action is `remind`.
struct ReminderNotice: Equatable {
    let title: String
    let body: String
    /// Set for a banner about one reminder; nil for a roll-up.
    let reminderID: String?
    /// The reminder came up later than `RickLimits.Reminders.lateAfter` after its time, as when the Mac slept through it, so it is not news that it just ended and is not read aloud.
    var late = false
}

enum ReminderNotices {
    /// More than this many due at once, as after a sleep, become one banner instead of a burst.
    static let separately = 3
    private static let titleLimit = 100, bodyLimit = 200

    /// One notice per reminder, or a single roll-up when many came due together. A reminder later than `RickLimits.Reminders.lateAfter` after its time says when it was due, which is its `nextAt` as it was claimed.
    /// A timer on time says it is done, and a late one says it ended. O(due).
    static func make(_ due: [Routine], at now: Date, calendar: Calendar = .current) -> [ReminderNotice] {
        guard !due.isEmpty else { return [] }
        if due.count > separately {
            let names = due.prefix(separately).map { clip($0.name, 40) }.joined(separator: ", ")
            return [ReminderNotice(title: String(localized: "\(due.count) reminders came due"), body: String(localized: "\(names) and \(due.count - separately) more"), reminderID: nil)]
        }
        return due.map { reminder in
            var parts: [String] = []
            let slot = reminder.nextAt, late = slot.map { now.timeIntervalSince($0) > RickLimits.Reminders.lateAfter } ?? false
            if late, let slot { parts.append(String(localized: "Missed at \(slot.formatted(date: .omitted, time: .shortened))")) }
            if !reminder.prompt.isEmpty { parts.append(clip(reminder.prompt, bodyLimit)) }
            let name = clip(reminder.name, titleLimit)
            let title = !reminder.timer ? name : late ? String(localized: "Timer ended: \(name)") : String(localized: "Timer done: \(name)")
            return ReminderNotice(title: title, body: parts.isEmpty ? String(localized: "Due now") : parts.joined(separator: ". "), reminderID: reminder.id, late: late)
        }
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }
}
