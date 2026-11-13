import Foundation
import RHome
import RMeetings
import RStore
import RTools

/// Reads the real stores for the `brief` tool's `BriefBuilder`. Everything stays on this Mac.
@MainActor
enum BriefReads {
    /// Reads are bounded so a long history costs nothing.
    static let readLimit = 50

    static func sources(core: RickCore) -> BriefSources {
        let reminders = core.reminderStore, waits = core.waitStore, journal = core.taskJournal, system = core.toolSystem
        return BriefSources(
            events: { interval in await events(interval, system: system) },
            reminders: { interval in
                ((try? await reminders.live(limit: 200)) ?? []).filter { interval.contains($0.dueAt) }.map { BriefReminder(id: $0.id, title: $0.title, due: $0.dueAt) }
            },
            meetingItems: { [weak core] since in
                guard let store = await core?.meetings?.store else { return [] }
                return await openMeetingItems(store, since: since)
            },
            tasks: {
                let week = Date.now.addingTimeInterval(-7 * 86_400)
                return ((try? await journal.list(limit: readLimit)) ?? []).filter { ($0.status == .needsApproval || $0.status == .needsInput) && $0.updatedAt > week }
                    .map { BriefItem(id: $0.id, source: .task, text: $0.goal, taskID: $0.id) }
            },
            followUps: { interval in
                ((try? await waits.list()) ?? []).compactMap { wait -> BriefItem? in
                    guard wait.state == .pending, wait.kind == WaitSpec.Kind.time.rawValue else { return nil }
                    let spec = try? JSONDecoder().decode(WaitSpec.self, from: Data(wait.spec.utf8))
                    let at = spec?.until ?? wait.deadlineAt
                    return interval.contains(at) ? BriefItem(id: wait.id, source: .followUp, text: spec?.text ?? wait.summary, due: at, taskID: wait.taskID) : nil
                }
            },
            activity: { [weak core] interval in await activity(interval, core: core) })
    }

    /// Calendar is read only once the person allowed it, so a brief never raises the prompt. The last related meeting's summary rides along as a prep hint for the first few events.
    private static func events(_ interval: DateInterval, system: ToolSystem) async -> [BriefEvent] {
        guard SystemAccess.calendar.status == .allowed, let found = try? await system.events.events(from: interval.start, to: interval.end) else { return [] }
        let meetings = await system.meetingsEnabled() ? system.meetings : nil
        var events: [BriefEvent] = []
        for event in found.sorted(by: { $0.start < $1.start }) {
            var prep: String?
            if let meetings, !event.allDay, events.count < BriefBuilder.rowCap,
               let hit = try? await meetings.search(event.title, from: nil, to: interval.start, limit: 1).first, let summary = hit.summary?.split(whereSeparator: \.isNewline).first {
                prep = String(localized: "Last time: \(String(summary))")
            }
            events.append(BriefEvent(id: event.id, title: event.title, start: event.start, allDay: event.allDay, prep: prep))
        }
        return events
    }

    /// The person's own action items, plus any with no owner, from meetings since `since` that are still open.
    private static func openMeetingItems(_ store: MeetingStore, since: Date) async -> [BriefItem] {
        var items: [BriefItem] = []
        for meeting in ((try? await store.meetings(limit: 20)) ?? []) where meeting.started >= since {
            for item in ((try? await store.actionItems(meeting: meeting.id)) ?? []) where item.status == .open && item.owner != .them {
                items.append(BriefItem(id: "m\(item.id)", source: .meeting, text: item.text, meetingID: meeting.id))
            }
        }
        return items
    }

    private static func activity(_ interval: DateInterval, core: RickCore?) async -> BriefActivity {
        guard let core else { return BriefActivity() }
        var result = BriefActivity()
        if let store = core.meetings?.store {
            result.meetings = ((try? await store.meetings(limit: readLimit)) ?? []).filter { interval.contains($0.started) && $0.state == .done }.count
        }
        return result
    }
}
