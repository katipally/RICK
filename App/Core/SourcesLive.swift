import Foundation
import RChat
import RHome
import RMeetings
import RSources
import RStore
import RTools
import os

/// Opens the personal sources' index and wires them to what the app already holds: Contacts, Calendar and Meetings. Starts nothing that is off.
@MainActor
enum SourcesLive {
    /// Nil when the index could not open; the rest of Rick runs without personal sources.
    static func start(core: RickCore, home: RickHome, meetings: MeetingStore?) async -> SourcesService? {
        let database: SourceDatabase
        do { database = try await SourceDatabase.open(directory: home.sources) }
        catch {
            RickLog.error("Personal sources could not open their index: \(error.localizedDescription)")
            return nil
        }
        // The service reads settings from its own threads, so it gets a locked copy and nothing here hops to the main actor.
        let settings = OSAllocatedUnfairLock(initialState: core.settingsFile.value)
        let (events, contacts, memory) = (core.toolSystem.events, core.toolSystem.contacts, core.toolSystem.memory)
        var environment = SourcesEnvironment()
        environment.contactsAllowed = { SystemAccess.contacts.status == .allowed }
        environment.contact = { query in
            guard let found = try? await contacts.search(query, limit: 5) else { return nil }
            let folded = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            let exact = found.filter { $0.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) == folded }
            guard let one = exact.count == 1 ? exact.first : found.count == 1 ? found.first : nil else { return nil }
            return ContactCard(name: one.name, phones: one.phones, emails: one.emails)
        }
        environment.events = { from, to in
            guard SystemAccess.calendar.status == .allowed else { return [] }
            return ((try? await events.events(from: from, to: to)) ?? []).filter { !$0.allDay }.map { SourceMoment(title: $0.title, location: $0.location, start: $0.start, end: $0.end) }
        }
        environment.meetings = { since in
            guard let meetings else { return [] }
            return ((try? await meetings.meetings(limit: 100)) ?? []).filter { $0.started >= since }.map { SourceMoment(title: $0.title, start: $0.started, end: $0.ended ?? $0.started) }
        }
        environment.modelLeavesMac = { await SideModel.backend().map { $0.provider != nil } }
        environment.learnWritingStyle = { [core] samples in
            try await WritingStyle.learn(samples, into: memory)
            await MainActor.run { core.memoryChanges += 1 }
        }
        let service = SourcesService(database: database, environment: environment, settings: { settings.withLock { $0 } })
        core.onSourcesChange = { [unowned core, weak service] in
            let latest = core.settingsFile.value
            settings.withLock { $0 = latest }
            service?.apply()
        }
        core.onQuiesce { await service.shutdown() }
        core.sources = service
        service.start()
        startAttention(core: core, service: service, meetings: meetings, settings: settings)
        return service
    }
}

extension SourcesLive {
    /// Mail, Messages and Calendar attention, and the promises found in sent texts. Opening the chat and the composer goes through `RickRuntime`, which waits for the app to finish starting.
    @MainActor
    fileprivate static func startAttention(core: RickCore, service: SourcesService, meetings: MeetingStore?, settings: OSAllocatedUnfairLock<RickSettings>) {
        let events = core.toolSystem.events, routines = core.routineStore
        let promises = PromiseWatcher(center: core.proactive, routines: routines, goals: core.goalStore, isOn: { [unowned core] in core.settingsFile.value.proactive.enabled && core.settingsFile.value.proactive.promises && core.settingsFile.value.sources.isOn(.messages) },
                                      openRoutines: { Task { try? await RickRuntime.shared.ready().manager.openRoutines() } })
        var environment = AttentionEnvironment()
        environment.events = { from, to in
            guard SystemAccess.calendar.status == .allowed else { return nil }
            return ((try? await events.events(from: from, to: to)) ?? []).map {
                AttentionEvent(id: $0.id, title: $0.title, start: $0.start, end: $0.end, allDay: $0.allDay, attendees: $0.attendees ?? [],
                               hasLink: MeetingLinks.hasLink($0.location) || MeetingLinks.hasLink($0.notes), busy: $0.busy ?? true, notes: $0.notes)
            }
        }
        environment.modelLeavesMac = { await SideModel.backend().map { $0.provider != nil } }
        environment.judge = { await AttentionJudge.judge($0) }
        environment.draft = { request in
            guard let services = try? await RickRuntime.shared.ready() else { return }
            services.manager.openChat()
            services.chat.startConversation(asking: request)
        }
        environment.show = { await DeepLink.open.show() }
        environment.reminders = { ((try? await routines.soonest(limit: 500)) ?? []).filter { $0.action == .remind }.map(\.name) }
        environment.memory = { [weak core] query in await core?.toolSystem.memory?.search(query, limit: AttentionEngine.memoryLimit).map(\.text) ?? [] }
        environment.openLoops = { [tasks = core.taskStore] words in
            guard !words.isEmpty, let found = try? await tasks.ledger(openLimit: 40, endedLimit: 0, endedSince: .distantFuture) else { return [] }
            return found.open.filter { task in
                let text = [task.title, task.doneWhen, task.waitingOn].compactMap { $0 }.joined(separator: " ").lowercased()
                return words.contains { text.contains($0) }
            }.compactMap { $0.title ?? $0.doneWhen }
        }
        environment.texts = { await promises.considerTexts($0) }
        let engine = AttentionEngine(center: core.proactive, store: service.attention, personal: service, meetings: core.toolSystem.meetings, settings: { [unowned core] in core.settingsFile.value }, environment: environment)
        engine.start()
        core.onAttentionChange = { [weak engine] in engine?.settingsChanged() }
        core.onQuiesce { engine.stop(); promises.stop() }
    }
}

/// Offers a routine when an app or site opens at about the same time on most weekdays. Yes drafts the routine switched off, for the person to read and turn on in Settings.
@MainActor
final class HabitSuggester {
    static let firstLook: Duration = .seconds(180)
    static let every: Duration = .seconds(6 * 3_600)
    static let awayRecheck: Duration = .seconds(900)
    static let makeAction = "make"
    private static let idPrefix = "habit:"

    private let center: ProactiveCenter
    private let sources: SourcesService
    private let routines: RoutineStore
    private let isOn: @MainActor () -> Bool
    private var task: Task<Void, Never>?

    init(center: ProactiveCenter, sources: SourcesService, routines: RoutineStore, isOn: @escaping @MainActor () -> Bool) {
        self.center = center; self.sources = sources; self.routines = routines; self.isOn = isOn
    }

    func start() {
        guard task == nil else { return }
        task = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: Self.firstLook)
            while !Task.isCancelled {
                let away = ScreenAway.isAway
                if !away { await self?.consider() }
                try? await Task.sleep(for: away ? Self.awayRecheck : Self.every)
            }
        }
    }

    func stop() { task?.cancel(); task = nil }

    /// Remembers what the person turned down, then offers the best habit not yet offered.
    func consider() async {
        guard isOn(), center.isEnabled else { return }
        for entry in center.history where entry.suggestion.hasPrefix(Self.idPrefix) && entry.declined {
            await sources.markHabit(String(entry.suggestion.dropFirst(Self.idPrefix.count)), "dismissed")
        }
        guard let habit = await sources.habitCandidates().first else { return }
        let suggestion = Suggestion(id: Self.idPrefix + habit.key, kind: .routine, urgency: .low, confidence: 0.7, title: String(localized: "You open \(habit.label) \(habit.sentence())"),
                                    detail: String(localized: "Make it a routine?"), expires: .now.addingTimeInterval(3 * 86_400),
                                    actions: [.init(id: Self.makeAction, label: String(localized: "Make routine"), role: .primary)])
        let decision = center.submit(suggestion) { [weak self] action in
            if action == Self.makeAction { await self?.draft(habit) }
        }
        if decision.outcome != .silent { await sources.markHabit(habit.key, "offered") }
    }

    private func draft(_ habit: Habit) async {
        let minute = min((habit.minute + 2) / 5 * 5, 23 * 60 + 55)
        let prompt = "Open \(habit.label) in the browser and tell me briefly what is new."
        do {
            let routine = try await routines.add(RoutineDraft(name: String(localized: "Open \(habit.label)"), prompt: prompt, schedule: .daily(hour: minute / 60, minute: minute % 60, weekdays: [2, 3, 4, 5, 6]), options: RoutineOptions(managed: true)))
            try await routines.setEnabled(routine.id, false)
            await sources.markHabit(habit.key, "accepted")
        } catch { RickLog.error("Could not draft a routine for \(habit.label): \(error.localizedDescription)") }
    }
}
