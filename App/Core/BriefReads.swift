import Foundation
import RCore
import RHome
import RStore
import RTools

/// Reads the real stores for the `brief` tool's `BriefBuilder`. Everything stays on this Mac.
@MainActor
enum BriefReads {
    /// Reads are bounded so a long history costs nothing.
    static let readLimit = 50

    static func sources(core: RickCore) -> BriefSources {
        let agenda = core.agendaStore, journal = core.taskJournal, system = core.toolSystem
        return BriefSources(
            events: { interval in await events(interval, system: system) },
            reminders: { interval in
                ((try? await agenda.list([.reminder, .timer])) ?? []).compactMap { item in
                    (item.notifiedAt ?? item.nextAt).flatMap { interval.contains($0) ? BriefReminder(id: item.id, title: item.title, due: $0) : nil }
                }
            },
            tasks: {
                let week = Date.now.addingTimeInterval(-7 * 86_400)
                return ((try? await journal.list(limit: readLimit)) ?? []).filter { ($0.status == .needsApproval || $0.status == .needsInput) && $0.updatedAt > week }
                    .map { BriefItem(id: $0.id, source: .task, text: $0.goal, taskID: $0.id) }
            },
            followUps: { interval in
                ((try? await agenda.list([.followUp])) ?? []).compactMap { item in
                    guard let at = item.nextAt, interval.contains(at) else { return nil }
                    return BriefItem(id: item.id, source: .followUp, text: item.note, due: at, taskID: item.taskID)
                }
            })
    }

    /// Calendar is read only once the person allowed it, so a brief never raises the prompt.
    private static func events(_ interval: DateInterval, system: ToolSystem) async -> [BriefEvent] {
        guard SystemAccess.calendar.status == .allowed, let found = try? await system.events.events(from: interval.start, to: interval.end) else { return [] }
        return found.sorted { $0.start < $1.start }.map { BriefEvent(id: $0.id, title: $0.title, start: $0.start, allDay: $0.allDay) }
    }
}
