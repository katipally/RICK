import Foundation
import Observation
import RChat
import RHome
import RModels
import RStore

/// When memory learns, and what the person sees of it. `MemoryLearner` does the reading: the person's own typed or spoken messages since it last looked, with the memories and lessons
/// that bear on them, in plain text any model can answer. A pass runs 90 s after a chat turn goes quiet, at launch, or when a long chat folds: when 3 messages wait, or 1 and 20 minutes passed
/// since the last pass, and never within 10 minutes of it. When only the clock holds it back, one wake is set for when it may run.
/// A low-stakes change is saved on its own when "Learn automatically" is on, as learned, and announced with Undo for the whole pass; the rest is offered for a Yes, which confirms it.
/// With no model selected, the background budget or the monthly cap spent, or a billed model offline, nothing is read. A provider failure moves no mark and is tried again later, waiting longer each time;
/// an answer that cannot be read even after Apple's on-device model tried pauses learning until Retry or `MemoryLearner.pausedRetry`.
@MainActor @Observable
final class MemorySuggester {
    private(set) var suggestions: [MemorySuggestion] = []
    /// Why the last Yes did not save, in words for the person.
    private(set) var error: String?
    private let core: RickCore
    /// The reader itself, whose `states` and `retry` the Memory screen uses. Nil without a memory store.
    @ObservationIgnored private(set) var learner: MemoryLearner?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The one pending retry, for when the cooldown or the message-count rule opens, or after a provider failure.
    @ObservationIgnored private var wakeTask: Task<Void, Never>?
    /// Provider failures in a row, for the backoff.
    @ObservationIgnored private var providerFailures = 0
    @ObservationIgnored private var offeredAt: [UUID: Date] = [:]
    @ObservationIgnored private var maintenance: Task<Void, Never>?
    @ObservationIgnored private var reflecting = false
    @ObservationIgnored private var lastPass: Date?
    /// A long chat folded, so the next pass skips the message-count rule.
    @ObservationIgnored private var forced = false
    @ObservationIgnored private let settle: Duration
    @ObservationIgnored private let now: @Sendable () -> Date
    /// Facts the person said No to, kept in `declined-facts.json` under `~/.rick/proactive`, so the same one is not offered again after a relaunch.
    @ObservationIgnored private(set) var declined: FIFOSet
    @ObservationIgnored private let declinedFile: URL
    private static let declinedLimit = 100
    private static let minimumMessages = 3
    private static let interval: TimeInterval = 1_200
    private static let cooldown: TimeInterval = 600
    private static let longestBackoff: TimeInterval = 6 * 3_600
    /// An offer nobody answered is dropped after this, and only the newest `offersKept` stay.
    private static let offerLifetime: TimeInterval = 3 * 86_400
    private static let offersKept = 20
    private static let lintInterval = Duration.seconds(86_400)
    /// What was learned in the current hour, so a run of saves is one notice.
    private var batch: [LearnedChange] = []
    private var batchHour = 0

    /// `ask` and `askOnDevice` are the learner's models; tests stand in for both.
    init(core: RickCore, settle: Duration = .seconds(90), now: @escaping @Sendable () -> Date = { Date() },
         ask: (@Sendable () async throws(SideJobRefusal) -> LearnerModel)? = nil, askOnDevice: (@Sendable () async -> LearnerModel?)? = { LearnerModel.onDevice }) {
        self.core = core
        self.settle = settle
        self.now = now
        declinedFile = core.home.proactive.appendingPathComponent("declined-facts.json")
        declined = FIFOSet((try? JSONDecoder().decode([String].self, from: Data(contentsOf: declinedFile))) ?? [])
        guard let store = core.toolSystem.memory else { return }
        let selected: @Sendable () async throws(SideJobRefusal) -> LearnerModel = { [weak core] () async throws(SideJobRefusal) -> LearnerModel in
            guard let core else { throw .noModel }
            return try await core.learnerModel()
        }
        learner = MemoryLearner(store: store, lessons: core.lessons, messages: { [database = core.database] mark in try await database.userMessages(after: mark, limit: MemoryOps.windowMessages) },
                                ask: ask ?? selected, askOnDevice: askOnDevice,
                                policy: { [weak self] in await self?.policy() ?? LearnerPolicy(saves: false, offers: false) },
                                report: { [weak self] report in await self?.received(report) }, now: now)
    }

    private func policy() -> LearnerPolicy { LearnerPolicy(saves: core.learnAutomatically, offers: core.memorySuggestions, declined: Set(declined.elements)) }

    /// When the learner last caught up, which the Mac publishes in its presence: the iPhone learns on its own only when the Mac has not for a day.
    @ObservationIgnored private(set) var learnedThrough: Date?

    /// Starts the launch pass and the daily maintenance. Maintenance reads no model.
    func start() {
        guard maintenance == nil, let store = core.toolSystem.memory else { return }
        maintenance = Task(priority: .utility) {
            while !Task.isCancelled {
                await store.lint()
                await core.lessons.lintLessons()
                await core.database.optimize()
                try? await Task.sleep(for: Self.lintInterval)
            }
        }
        guard task == nil else { return }
        task = Task(priority: .utility) { [weak self] in await self?.reflect() }
    }

    /// A chat turn just ended. The pass runs once the chat has been quiet for `settle`, so a run of messages is read together.
    func turnEnded() {
        guard !reflecting else { return }
        task?.cancel()
        task = Task { [weak self, settle] in
            try? await Task.sleep(for: settle)
            guard !Task.isCancelled else { return }
            await self?.reflect()
        }
    }

    /// A long chat folded what its model sees. The pass waits out `settle` like `turnEnded`, then runs past the message-count rule, though never inside the cooldown.
    func folded() {
        forced = true
        turnEnded()
    }

    /// Runs the learner when at least `minimumMessages` are waiting, a fold asked for it, or `interval` has passed since the last pass, never within `cooldown` of the last,
    /// and never while learning is off or power is short. A refusal for want of a model waits for the next turn; any other refusal or failure backs off.
    func reflect() async {
        guard core.memorySuggestions || core.learnAutomatically, let learner, let store = core.toolSystem.memory, Self.canSpendPower, !reflecting else { return }
        if let lastPass, now().timeIntervalSince(lastPass) < Self.cooldown { return wake(at: lastPass.addingTimeInterval(Self.cooldown)) }
        reflecting = true
        defer { reflecting = false }
        let forced = self.forced
        self.forced = false
        let cutoff = now().addingTimeInterval(-MemoryLearner.backlog)
        let mark = await store.reflectMark().flatMap { $0.createdAt >= cutoff ? $0 : nil } ?? ReflectMark(createdAt: cutoff, messageID: "")
        guard let waiting = try? await core.database.userMessages(after: mark, limit: Self.minimumMessages) else { return }
        // Caught up counts as learned, so a Mac with nothing new to read still tells the iPhone not to learn on its own.
        guard !waiting.isEmpty else { learnedThrough = now(); return }
        if waiting.count < Self.minimumMessages, !forced, let lastPass, now().timeIntervalSince(lastPass) < Self.interval { return wake(at: lastPass.addingTimeInterval(Self.interval)) }
        lastPass = now()
        let outcome = await learner.runIfDue(now: now())
        learnedThrough = await learner.learnedThrough
        switch outcome {
        case .done: providerFailures = 0
        case .skipped, .refused(.noModel): break
        case .paused: wake(at: now().addingTimeInterval(MemoryLearner.pausedRetry))
        case .refused(let refusal): backOff(String(describing: refusal))
        case .failed(let why): backOff(why)
        }
    }

    /// Sets the one pending wake, replacing any other. Nothing survives a quit: `start` reads once at launch.
    private func wake(at date: Date) {
        wakeTask?.cancel()
        let delay = max(date.timeIntervalSince(now()), 1)
        wakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !reflecting else { return }
            // Moved to `task` first, so a wake the pass sets for later does not cancel the pass itself, and `clear` still can.
            task?.cancel()
            (task, wakeTask) = (wakeTask, nil)
            await reflect()
        }
    }

    /// The model could not be reached or may not run now (key, credit, rate, timeout, server, network, budget): no mark moved,
    /// and the pass tries again after a wait that doubles each time, from the cooldown up to `longestBackoff`.
    private func backOff(_ why: String) {
        providerFailures += 1
        RickLog.error("Could not learn from recent chats, will try again later: \(why)")
        wake(at: now().addingTimeInterval(min(Self.cooldown * pow(2, Double(providerFailures - 1)), Self.longestBackoff)))
    }

    private func received(_ report: LearnerReport) {
        offer(report.offered.filter { suggestion in !suggestions.contains { $0.fact == suggestion.fact && $0.archives == suggestion.archives } })
        announce(report.saved)
    }

    /// Adds `fresh` to what is offered, after dropping offers older than `offerLifetime`, and keeps the newest `offersKept`. O(S) for S offers.
    private func offer(_ fresh: [MemorySuggestion]) {
        let cutoff = now().addingTimeInterval(-Self.offerLifetime)
        for suggestion in fresh { offeredAt[suggestion.id] = now() }
        let kept = Array((suggestions.filter { (offeredAt[$0.id] ?? .distantPast) >= cutoff } + fresh).suffix(Self.offersKept))
        if kept != suggestions { suggestions = kept }
        let live = Set(kept.map(\.id))
        offeredAt = offeredAt.filter { live.contains($0.key) }
    }

    /// One low-priority notice per hour, refreshed in place as more is learned. The proactive policy decides whether it shows as a pill or waits for "brief me".
    private func announce(_ saved: [LearnedChange]) {
        guard !saved.isEmpty else { return }
        let hour = Int(Date.now.timeIntervalSince1970 / 3_600)
        if hour != batchHour { (batch, batchHour) = ([], hour) }
        batch += saved
        let items = batch
        let line = { (item: LearnedChange) in (item.isArchive ? String(localized: "No longer true: ") : "") + String(item.fact.text.prefix(90)) }
        let title = items.count == 1 ? (items[0].isArchive ? line(items[0]) : String(localized: "Learned: \(line(items[0]))")) : String(localized: "Updated \(items.count) memories")
        let notice = Suggestion(id: "memory-learned-\(hour)", kind: .memory, urgency: .low, confidence: 0.95, title: title,
                                detail: items.count == 1 ? nil : items.map(line).joined(separator: "\n"),
                                actions: [.init(id: "review", label: String(localized: "Review"), role: .primary), .init(id: "undo", label: String(localized: "Undo"))], pattern: "memory-learned")
        core.proactive.submit(notice) { [weak self] action in
            if action == "review" { await DeepLink.memory(fact: nil).show() } else { await self?.undo(items) }
        }
    }

    /// Takes back every pass in the notice whole, in both stores, skipping a fact changed since, then declines what was added so it is not learned again.
    private func undo(_ items: [LearnedChange]) async {
        for group in Set(items.map(\.group)) {
            await core.toolSystem.memory?.undoGroup(group)
            await core.lessons.undoGroup(group)
        }
        for item in items where !item.isLesson && !item.isArchive { reject(item.fact.text) }
    }

    func accept(_ suggestion: MemorySuggestion) {
        suggestions.removeAll { $0.id == suggestion.id }
        guard let store = core.toolSystem.memory else { return }
        Task { [weak self] in
            do {
                if suggestion.fact.isEmpty {
                    for id in suggestion.archives { try await store.archive(id: id, reason: suggestion.reason, by: "user") }
                } else {
                    // The person's Yes confirms it, and makes them the one who did.
                    let saved = try await store.remember(suggestion.fact, source: suggestion.source, origin: "chat", kind: suggestion.kind, status: .confirmed, on: suggestion.on, until: suggestion.until,
                                                         replacing: suggestion.replacing, did: suggestion.did,
                                                         writer: MemoryWriter(path: .tool, messageID: suggestion.writer?.messageID, surface: suggestion.writer?.surface))
                    for id in suggestion.archives where id != saved.id { try await store.archive(id: id, reason: .merged, by: saved.id) }
                }
            } catch { self?.error = error.localizedDescription }
        }
    }

    func decline(_ suggestion: MemorySuggestion) {
        suggestions.removeAll { $0.id == suggestion.id }
        if !suggestion.fact.isEmpty { reject(suggestion.fact) }
    }

    /// Remembers that this fact is not wanted, so it is not offered or saved again.
    private func reject(_ fact: String) {
        declined.insert(fact.lowercased(), limit: Self.declinedLimit)
        do {
            try FileManager.default.createDirectory(at: declinedFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(declined.elements).write(to: declinedFile, options: .atomic)
        } catch { RickLog.error("Could not save declined memory suggestions: \(error.localizedDescription)") }
    }

    /// The next message was sent or the chat changed. A pass still waiting out `settle` starts over when the next turn ends; one already reading runs to the end, since it was paid for
    /// and a fact changed meanwhile is left alone. Offers stay until answered or `offerLifetime` passes.
    func chatMoved() {
        if !reflecting { task?.cancel(); task = nil }
        offer([])
        error = nil
    }

    /// Drops what is offered and stops looking, a pass mid-read included: the data is being erased.
    func clear() {
        task?.cancel(); task = nil
        wakeTask?.cancel(); wakeTask = nil
        (suggestions, offeredAt) = ([], [:])
        error = nil
    }

    /// Model reads wait out Low Power Mode, serious heat and a battery under 20%.
    private static var canSpendPower: Bool {
        let system = ProcessInfo.processInfo
        return !system.isLowPowerModeEnabled && !system.onLowBattery && system.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }
}

extension RickCore {
    /// The model memory learns with: `background_model` when set ("apple" for Apple's on-device model, else `provider:model`), otherwise the chat model.
    /// Held to the background budget, the network and the monthly cap, and what it costs is spent as background.
    func learnerModel() async throws(SideJobRefusal) -> LearnerModel {
        let setting = settingsFile.value.backgroundModel
        let backend: LocalBackend
        if let choice = ModelArgument(setting) {
            await keysReady()
            guard let chosen = await router(choice: choice).sideBackend(local: deferredModel().backend) else { throw .noModel }
            try await SideModel.admits(chosen)
            backend = chosen
        } else {
            backend = try await SideModel.admit()
        }
        guard spend.allows(.background, cap: settingsFile.value.spendMonthlyCap) else { throw .budgetSpent }
        return .on(backend, priced: setting.isEmpty ? settingsFile.value.model : setting, ledger: spend, prices: home.prices)
    }
}
