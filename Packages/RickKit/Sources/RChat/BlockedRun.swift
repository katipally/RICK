import Foundation

/// What a run nobody watches says when approvals it needed were declined, so the person is told plainly instead of reading a quiet success.
public enum BlockedRun {
    public static let lead = "Blocked, needs approval: "
    public static let headlineLimit = 70

    /// One line naming the first action and how many others, nil when nothing was declined.
    public static func note(_ asked: [String]) -> String? {
        var seen = Set<String>()
        let distinct = asked.filter { seen.insert($0).inserted }
        guard let first = distinct.first else { return nil }
        return lead + first + (distinct.count > 1 ? " and \(distinct.count - 1) more" : "") + ". Nobody approved it, so it was skipped. Allow it for the routine, or Run now."
    }
}
