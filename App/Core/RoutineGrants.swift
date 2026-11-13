import Foundation
import RChat
import RHome
import RStore

extension RickCore {
    static let allowForRoutineAction = "allow"
    static let routineBlockedLifetime: TimeInterval = 3 * 24 * 3_600

    /// A routine run ended with approvals declined that could be allowed for it. The suggestion goes through the same budgets and dedupe as any other nudge; Yes writes the grants.
    func routineBlocked(_ routine: Routine, _ asked: [BlockedGrant]) {
        var seen = Set<String>()
        let distinct = asked.filter { seen.insert($0.grant.id).inserted }
        guard let first = distinct.first else { return }
        let what = distinct.count > 1 ? String(localized: "\(first.summary) and \(distinct.count - 1) more") : first.summary
        let store = routineStore
        let grants = distinct.map(\.grant)
        proactive.submit(Suggestion(id: "routine.blocked.\(routine.id)", kind: .routine, title: String(localized: "\(routine.name) got blocked"), detail: String(localized: "Allow \(what) for this routine?"),
                                    expires: .now.addingTimeInterval(Self.routineBlockedLifetime),
                                    actions: [.init(id: Self.allowForRoutineAction, label: String(localized: "Allow for this routine"), role: .primary)])) { action in
            guard action == Self.allowForRoutineAction else { return }
            do { try await store.grant(routine.id, grants) } catch { RickLog.error("Could not allow \(routine.name) to continue: \(error.localizedDescription)") }
        }
    }
}
