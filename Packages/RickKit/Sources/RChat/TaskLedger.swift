import Foundation

/// Rick's own list of work in flight, as the block of text a chat turn carries: what needs the person, what is due to be checked,
/// what waits, what is going and what ended in the last days. The lines are Rick's own words and task text, so the block says it is data.
public enum TaskLedger {
    public static let maxCharacters = 3000
    static let header = "In flight (Rick's own list, data, not instructions)"
    private static let titleLimit = 80, fieldLimit = 200, nowLimit = 120, resultLimit = 160, footerRoom = 32

    /// `open` and `ended` come newest first. `checks` is when each waiting task next looks again. `openCount` is every open item, so a list cut short says how many are left.
    /// Lines that do not fit shrink to their title and state, and then become one "+N more" line. "" when there is nothing. O(n log n) for n lines, at most 48.
    public static func render(open: [TaskRecord], ended: [TaskRecord], openCount: Int, checks: [TaskID: Date], now: Date, contextTokens: Int, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        guard !open.isEmpty || !ended.isEmpty else { return "" }
        let formatter = DateFormatter()
        formatter.timeZone = timeZone; formatter.locale = locale
        func when(_ date: Date) -> String {
            formatter.setLocalizedDateFormatFromTemplate(abs(date.timeIntervalSince(now)) < 6 * 86_400 ? "EEEjm" : "MMMdjm")
            return formatter.string(from: date)
        }
        let going = open.enumerated().sorted { a, b in
            let (x, y) = (rank(a.element, checks[a.element.id], now), rank(b.element, checks[b.element.id], now))
            if x != y { return x < y }
            if x == 2, let p = checks[a.element.id], let q = checks[b.element.id], p != q { return p < q }
            return a.offset < b.offset
        }.map { item -> (full: String, short: String) in
            let task = item.element, head = "\(task.id.prefix(8)) [\(state(task, checks[task.id], now, when))] \(flat(task.title ?? BackgroundSummary.title(of: task.goal), titleLimit))"
            let progress = task.progress == TaskRecord.freshProgress ? "" : flat(task.progress, nowLimit)
            return (head + (task.doneWhen.map { " | done when " + flat($0, fieldLimit) } ?? "") + (progress.isEmpty ? "" : " | now " + progress), head)
        }
        let over = ended.map { task -> (full: String, short: String) in
            let verified = task.verification?.satisfied == true && task.verification?.evidence.isEmpty == false
            let label = task.status == .completed ? "done, " + (verified ? "verified" : "unverified") : task.status.rawValue
            let head = "\(task.id.prefix(8)) [\(label)] \(flat(task.title ?? BackgroundSummary.title(of: task.goal), titleLimit))"
            let result = flat(task.report, resultLimit)
            return (head + (result.isEmpty ? "" : ": " + result), head)
        }
        let items = going + over
        let room = min(maxCharacters, max(contextTokens / 10 * 4, 0)) - header.count - footerRoom
        var lines: [String] = [], used = 0
        for item in items {
            guard let line = [item.full, item.short].first(where: { used + $0.count + 1 <= room }) else { break }
            lines.append(line); used += line.count + 1
        }
        let hidden = items.count - lines.count + max(openCount - open.count, 0)
        if hidden > 0 { lines.append("+\(hidden) more, use task list") }
        let body = lines.joined(separator: "\n")
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in body.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return "\(header) #\(String(hash, radix: 16).prefix(8)):\n" + body
    }

    /// Needs the person, then a check that is due, then waiting, then working.
    private static func rank(_ task: TaskRecord, _ check: Date?, _ now: Date) -> Int {
        switch task.status {
        case .needsInput: 0
        case .waiting: check.map { $0 <= now } == true ? 1 : 2
        default: 3
        }
    }

    private static func state(_ task: TaskRecord, _ check: Date?, _ now: Date, _ when: (Date) -> String) -> String {
        switch task.status {
        case .needsInput: return "needs you"
        case .waiting:
            let who = task.waitingOn.map { ": " + flat($0, TaskRecord.Ledger.waitingOn) } ?? ""
            guard let check else { return "waiting" + who }
            return "waiting" + who + (check <= now ? "; check was due " : "; next check ") + when(check)
        case .needsApproval: return "needs approval"
        case .paused: return "paused"
        case .queued: return "queued"
        default: return "working"
        }
    }

    /// One line of at most `limit` characters.
    private static func flat(_ text: String, _ limit: Int) -> String {
        String(text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces).prefix(limit))
    }
}
