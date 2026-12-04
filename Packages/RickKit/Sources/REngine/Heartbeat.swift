import Foundation
import RStore

/// What one due heartbeat slot runs: the prompt, and the tasks it covers so they are marked as run once it ends.
struct HeartbeatRun: Sendable, Equatable {
    var prompt: String
    var due: [String]
}

enum HeartbeatDecision: Sendable, Equatable {
    /// The slot is not used: outside the active hours or in the person's quiet hours.
    case skip(RunSkip, String)
    /// Nothing is due, so the slot costs no model call.
    case quiet(String)
    case run(HeartbeatRun)
}

/// Decides what `~/.rick/HEARTBEAT.md` does at each of its slots. A slot where no task is due, or the file is empty, claims itself as quiet and calls no model.
struct Heartbeat: Sendable {
    /// A task is due a little before its interval is over, so a slot that comes a few seconds early does not push it a whole slot later.
    static let slack: TimeInterval = 30
    static let lookAhead: TimeInterval = 7 * 86_400
    let load: @Sendable () async throws -> RoutineFile
    let lastRun: @Sendable (String) async throws -> Date?
    /// The person's quiet hours, as `EngineHost.goalGate` answers them. Anything but `quietHours` is ignored: a heartbeat does not wait for the person to be idle.
    let quiet: @Sendable () async -> RunSkip?

    /// O(tasks) reads of when each last ran.
    func decide(now: Date, in zone: TimeZone) async -> HeartbeatDecision {
        let file: RoutineFile
        do { file = try await load() } catch { return .quiet("The heartbeat file could not be read: \(error.localizedDescription)") }
        guard let spec = file.heartbeat else { return .quiet("The heartbeat file has no heartbeat settings.") }
        guard spec.isActive(minute: Self.minute(of: now, in: zone)) else { return .skip(.quietHours, "Skipped: outside the heartbeat's active hours.") }
        if await quiet() == .quietHours { return .skip(.quietHours, "Skipped: it is quiet hours, so the heartbeat waits.") }
        let tasks = await due(spec, now: now)
        guard !tasks.isEmpty || (spec.tasks.isEmpty && Self.hasChecklist(file.body)) else { return .quiet(spec.tasks.isEmpty ? "Nothing to check: the heartbeat file is empty." : "No task is due.") }
        return .run(HeartbeatRun(prompt: Self.prompt(tasks: tasks, body: file.body), due: tasks.map(\.name)))
    }

    /// The tasks whose interval has passed since they last ran. A task that never ran is due.
    func due(_ spec: HeartbeatSpec, now: Date) async -> [HeartbeatSpec.Task] {
        var due: [HeartbeatSpec.Task] = []
        for task in spec.tasks {
            let last = try? await lastRun(task.name)
            if last.map({ now.timeIntervalSince($0) >= TimeInterval(task.every) - Self.slack }) ?? true { due.append(task) }
        }
        return due
    }

    /// When to wake a sleeping Mac for the heartbeat: the first slot at or after `nextAt`, on the grid of `every` seconds, where a task is due, moved to the start of the active hours when it falls outside them.
    /// Nil when nothing would be due within a week, so a Mac is never woken for a slot that costs nothing. O(tasks).
    func wake(after now: Date, nextAt: Date, every: Int, zone: TimeZone) async -> Date? {
        guard let file = try? await load(), let spec = file.heartbeat else { return nil }
        var ready = nextAt
        if spec.tasks.isEmpty {
            guard Self.hasChecklist(file.body) else { return nil }
        } else {
            ready = .distantFuture
            for task in spec.tasks {
                let last = try? await lastRun(task.name)
                ready = min(ready, last.map { $0.addingTimeInterval(TimeInterval(task.every) - Self.slack) } ?? nextAt)
            }
        }
        let step = TimeInterval(max(every, RoutineSchedule.minimumInterval))
        var slot = nextAt
        if ready > slot { slot = nextAt.addingTimeInterval(step * ((ready.timeIntervalSince(nextAt)) / step).rounded(.up)) }
        if let from = spec.activeFrom, !spec.isActive(minute: Self.minute(of: slot, in: zone)) {
            slot = slot.addingTimeInterval(TimeInterval(((from - Self.minute(of: slot, in: zone) + 1_440) % 1_440) * 60))
        }
        return slot > now && slot.timeIntervalSince(now) < Self.lookAhead ? slot : nil
    }

    /// The prompt for a run: the due tasks, then the file's own words. All of it is the person's own file, so nothing here is fenced as data.
    static func prompt(tasks: [HeartbeatSpec.Task], body: String) -> String {
        var text = "This is a heartbeat check. Do each item below. If nothing needs the person's attention, reply exactly \(RoutineOptions.heartbeatToken)."
        if !tasks.isEmpty { text += "\n\nDue now:\n" + tasks.map { "- \($0.name): \($0.prompt)" }.joined(separator: "\n") }
        let rest = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rest.isEmpty { text += "\n\n" + (tasks.isEmpty ? "Checklist:\n" : "Standing instructions:\n") + rest }
        return text
    }

    /// A body with any line that is not blank or a heading. O(body).
    static func hasChecklist(_ body: String) -> Bool {
        body.split(whereSeparator: \.isNewline).contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && !trimmed.hasPrefix("#")
        }
    }

    /// Minutes after midnight in `zone`.
    static func minute(of date: Date, in zone: TimeZone) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }
}
