import AppKit
import Foundation
import RHome
import RMeetings
import RStore
import RTimeline
import RTools

/// Runs the morning and end-of-day briefs: reads the real stores for `BriefBuilder`, carries out a row's button, and tells `BriefScheduler` when the Mac was unlocked, woke, or changed its clock.
/// Everything is shown on this Mac; the screen digest's wording never goes to a model or a notification.
@MainActor
final class BriefLive {
    static let slowTick: Duration = .seconds(60)
    /// Reads are bounded so a long history costs nothing.
    static let readLimit = 50

    private let scheduler: BriefScheduler
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []
    private var ticker: Task<Void, Never>?

    init(core: RickCore, presence: SystemPresence) {
        scheduler = BriefScheduler(center: core.proactive, builder: BriefBuilder(sources: Self.sources(core: core)), settings: { [unowned core] in core.settingsFile.value.proactive },
                                   url: core.home.proactive.appendingPathComponent("briefs.json"), isAvailable: { presence.reason == nil },
                                   perform: { [weak core] action, brief in if let core { await Self.perform(action, brief: brief, core: core) } })
    }

    /// An unlock is the moment the person is back, so it skips the presence reading, which can still say locked for a few seconds. Everything else waits for the Mac to be in use.
    func start() {
        guard ticker == nil else { return }
        let check: @Sendable (Bool) -> Void = { [weak self] unlocked in Task { @MainActor in await self?.scheduler.evaluate(unlocked: unlocked) } }
        let distributed = DistributedNotificationCenter.default(), workspace = NSWorkspace.shared.notificationCenter, center = NotificationCenter.default
        observers = [(distributed, distributed.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: nil) { _ in check(true) })]
            + [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification].map { name in
                (workspace, workspace.addObserver(forName: name, object: nil, queue: nil) { _ in check(false) })
            }
            + [Notification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange].map { name in (center, center.addObserver(forName: name, object: nil, queue: nil) { _ in check(false) }) }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                await self?.scheduler.evaluate()
                try? await Task.sleep(for: Self.slowTick)
            }
        }
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
        observers.forEach { $0.center.removeObserver($0.token) }
        observers = []
    }

    // MARK: - Actions

    static func perform(_ action: BriefAction, brief: Brief, core: RickCore) async {
        switch action {
        case .done(let id):
            do { _ = try await core.reminderStore.complete(id) } catch { RickLog.error("Reminder \(id) could not be completed from the brief: \(error.localizedDescription)") }
        case .remindTomorrow:
            _ = await remindTomorrow(brief.leftovers, store: core.reminderStore, now: .now, calendar: .autoupdatingCurrent)
        case .openReminders: await DeepLink.reminders.show()
        case .openMemory: await DeepLink.memory(fact: nil).show()
        case .openTimeTravel: await DeepLink.timeTravel.show()
        case .openChat(let id): await DeepLink.chat(id).show()
        case .openFrame(let id): await DeepLink.frame(id).show()
        case .openTask(let id): if let services = try? await RickRuntime.shared.ready() { services.manager.openTask(id) }
        }
    }

    /// One reminder at 9:00 tomorrow for each leftover, keeping its links. Returns how many were made; one that cannot be stored does not stop the rest.
    static func remindTomorrow(_ items: [BriefItem], store: ReminderStore, now: Date, calendar: Calendar) async -> Int {
        let due = BriefBuilder.tomorrowMorning(after: now, calendar: calendar)
        var made = 0
        for item in items.prefix(readLimit) {
            let title = String(item.text.prefix(ReminderStore.maxTitle))
            do {
                _ = try await store.add(ReminderDraft(title: title, dueAt: due, why: String(localized: "From your brief"), frameID: item.frameID, chatID: item.chatID, meetingID: item.meetingID, taskID: item.taskID), now: now)
                made += 1
            } catch { RickLog.error("A brief item could not become a reminder: \(error.localizedDescription)") }
        }
        return made
    }

    // MARK: - Sources

    static func sources(core: RickCore) -> BriefSources {
        let reminders = core.reminderStore, waits = core.waitStore, journal = core.taskJournal, system = core.toolSystem
        return BriefSources(
            events: { interval in await events(interval, system: system) },
            reminders: { interval in
                ((try? await reminders.live(limit: 200)) ?? []).filter { interval.contains($0.dueAt) }.map { BriefReminder(id: $0.id, title: $0.title, due: $0.dueAt) }
            },
            screenItems: { [weak core] since in
                guard let digest = await core?.timelineService?.digest else { return [] }
                let found = (try? await digest.items(since: since, kinds: [.promise, .openLoop], minConfidence: 0.5, limit: readLimit)) ?? []
                return found.map { BriefItem(id: $0.id, source: $0.kind == .promise ? .promise : .openLoop, text: $0.text, due: $0.due, frameID: $0.frameID) }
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
        let policy = FrameAttachPolicy(settings: core.settingsFile.value, ownBundleID: Bundle.main.bundleIdentifier)
        if let store = await core.timelineStore, let found = try? await store.activity(from: interval.start, to: interval.end, app: nil, visible: { policy.shows(bundleID: $0, app: $1, windowTitle: $2) }) {
            result.apps = found.apps.map { .init(name: $0.app, seconds: $0.seconds) }
        }
        if let digest = await core.timelineService?.digest, let hours = try? await digest.digests(in: interval) {
            var tally: [String: Int] = [:]
            for topic in hours.flatMap(\.topics) { tally[topic, default: 0] += 1 }
            result.topics = tally.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(3).map(\.key)
        }
        if let store = await core.meetings?.store {
            result.meetings = ((try? await store.meetings(limit: readLimit)) ?? []).filter { interval.contains($0.started) && $0.state == .done }.count
        }
        return result
    }
}
