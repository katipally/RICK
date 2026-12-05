import CryptoKit
import Foundation
import RCore
import RHome
import RStore

/// Decides in code whether a watch run's report reaches the person: never for no change, once per matter, and at most a few a day by the proactive volume.
/// Quiet hours and waiting while the person is busy are left to the proactive center it hands the suggestion to. O(summary length) per report.
enum WatchDelivery {
    /// Watch pings a day for each volume.
    static func dailyCap(_ volume: ProactiveVolume) -> Int {
        switch volume {
        case .off: 0
        case .low: 3
        case .normal: 6
        case .high: 12
        }
    }

    /// The key that says two reports are the same news: the run's own, else SHA-256 of the summary in lower case with its whitespace runs made single spaces.
    static func matter(_ given: String?, summary: String) -> String {
        if let given = given?.trimmingCharacters(in: .whitespacesAndNewlines), !given.isEmpty { return given }
        let normalized = summary.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The suggestion for a report, nil when it stays quiet. `item` is the watch as it was before this run was recorded, so its `matter` is the last news sent.
    static func suggestion(for item: AgendaItem, task: TaskID, outcome: WatchOutcome, summary: String, matter: String, sentToday: Int, volume: ProactiveVolume) -> Suggestion? {
        guard outcome != .noChange, matter != item.matter, sentToday < dailyCap(volume) else { return nil }
        let urgent = outcome == .needsAttention || outcome == .blocked
        return Suggestion(id: "watch-\(item.id)-\(matter.prefix(16))", kind: .watch, urgency: urgent ? .urgent : .normal, title: item.title, detail: summary,
                          links: Suggestion.Links(taskId: task), audience: urgent ? .needsYou : .fyi)
    }
}
