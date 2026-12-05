import Foundation
import RChat
import RHome
import RSources
import RStore
import RTools
import os

/// Opens the personal sources' index and wires them to what the app already holds: Contacts and Calendar. Starts nothing that is off.
@MainActor
enum SourcesLive {
    /// Nil when the index could not open; the rest of Rick runs without personal sources.
    static func start(core: RickCore, home: RickHome) async -> SourcesService? {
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
        environment.modelLeavesMac = { await SideModel.backend().map { $0.provider != nil } }
        environment.learnWritingStyle = { samples in try await WritingStyle.learn(samples, into: memory) }
        let service = SourcesService(database: database, environment: environment, settings: { settings.withLock { $0 } })
        core.onSourcesChange = { [unowned core, weak service] in
            let latest = core.settingsFile.value
            settings.withLock { $0 = latest }
            service?.apply()
        }
        core.onQuiesce { await service.shutdown() }
        core.sources = service
        service.start()
        startAttention(core: core, service: service, settings: settings)
        return service
    }
}

extension SourcesLive {
    /// Mail, Messages and Calendar attention, and the promises found in sent texts. Opening the chat and the composer goes through `RickRuntime`, which waits for the app to finish starting.
    @MainActor
    fileprivate static func startAttention(core: RickCore, service: SourcesService, settings: OSAllocatedUnfairLock<RickSettings>) {
        let events = core.toolSystem.events, agenda = core.agendaStore
        let promises = PromiseWatcher(center: core.proactive, agenda: agenda, isOn: { [unowned core] in core.settingsFile.value.proactive.enabled && core.settingsFile.value.proactive.promises && core.settingsFile.value.sources.isOn(.messages) },
                                      openActivity: { Task { try? await RickRuntime.shared.ready().manager.openActivity() } })
        var environment = AttentionEnvironment()
        environment.events = { from, to in
            guard SystemAccess.calendar.status == .allowed else { return nil }
            return ((try? await events.events(from: from, to: to)) ?? []).map {
                AttentionEvent(id: $0.id, title: $0.title, start: $0.start, end: $0.end, allDay: $0.allDay, attendees: $0.attendees ?? [],
                               hasLink: CallLink.isIn($0.location) || CallLink.isIn($0.notes), busy: $0.busy ?? true, notes: $0.notes)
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
        environment.reminders = { ((try? await agenda.list([.reminder])) ?? []).map(\.title) }
        environment.memory = { [weak core] query in await core?.toolSystem.memory?.search(query, limit: AttentionEngine.memoryLimit).map(\.text) ?? [] }
        environment.openLoops = { [tasks = core.taskStore] words in
            guard !words.isEmpty, let found = try? await tasks.ledger(openLimit: 40, endedLimit: 0, endedSince: .distantFuture) else { return [] }
            return found.open.filter { task in
                let text = [task.title, task.doneWhen, task.waitingOn].compactMap { $0 }.joined(separator: " ").lowercased()
                return words.contains { text.contains($0) }
            }.compactMap { $0.title ?? $0.doneWhen }
        }
        environment.texts = { await promises.considerTexts($0) }
        let engine = AttentionEngine(center: core.proactive, store: service.attention, personal: service, settings: { [unowned core] in core.settingsFile.value }, environment: environment)
        engine.start()
        core.onAttentionChange = { [weak engine] in engine?.settingsChanged() }
        core.onQuiesce { engine.stop(); promises.stop() }
    }
}

/// A video call address in an event's location or notes, which makes an event without attendees worth preparing for.
private enum CallLink {
    /// Host suffixes and the path prefixes that make one a call (none listed means any path).
    private static let rules: [(host: String, paths: [String])] = [
        ("meet.google.com", []), ("zoom.us", ["/j", "/wc", "/my"]), ("zoomgov.com", ["/j", "/wc"]),
        ("teams.microsoft.com", []), ("teams.cloud.microsoft", []), ("teams.live.com", []),
        ("webex.com", ["/meet", "/join", "/j.php", "/webappng"]), ("whereby.com", []), ("gotomeet.me", []), ("gotomeeting.com", []),
        ("bluejeans.com", []), ("facetime.apple.com", ["/join"]), ("slack.com", ["/huddle"])
    ]

    /// O(text).
    static func isIn(_ text: String) -> Bool {
        guard !text.isEmpty, let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return false }
        return detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).contains { match in
            guard let url = match.url, let host = url.host()?.lowercased() else { return false }
            let path = url.path().lowercased()
            return rules.contains { rule in (host == rule.host || host.hasSuffix("." + rule.host)) && (rule.paths.isEmpty || rule.paths.contains { path.hasPrefix($0) }) }
        }
    }
}
