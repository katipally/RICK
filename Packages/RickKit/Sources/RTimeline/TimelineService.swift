import Foundation
import RHome
import Synchronization

/// What the capture is doing, for the Time Travel tab.
public enum TimelineStatus: Sendable, Equatable {
    case off
    case capturing
    /// The person paused it.
    case paused
    /// The Mac is locked or asleep; the text says so, ready to show.
    case away(String)
    /// Screen Recording or Accessibility is missing or was taken back.
    case permissionMissing
}

/// Remembers the screen while Time Travel is on: starts and stops the capture loop as settings, pauses and the lock state ask.
/// The app calls `start()` at launch, `apply()` when settings change, and `stop()` when it quits. Compaction and retention run beside the capture loop
/// whether or not it is capturing, so turning Time Travel off or pausing it never leaves old frames past their retention.
public final class TimelineService: Sendable {
    private struct Run {
        var engine: CaptureEngine
        var task: Task<Void, Never>
    }

    private struct State {
        var run: Run?
        /// The latest run, still winding down or not, which a new run waits for.
        var last: Task<Void, Never>?
        /// When the user paused with the loop running; the next run records the span as a gap.
        var pausedSince: Date?
        var maintenance: Task<Void, Never>?
        var digesting: Task<Void, Never>?
        /// The running capture found Screen Recording or Accessibility lapsed.
        var lapsed = false
        /// Set by `shutdown()`: nothing starts again.
        var closed = false
        /// The base cadence with the power profile applied: what the capture loop and compaction work to now.
        var tuned = CaptureCadence.standard
    }

    private let store: TimelineStore
    private let settings: @Sendable () -> RickSettings
    private let away: @Sendable () -> String?
    private let sources: CaptureSources
    private let cadence: CaptureCadence
    /// Nil leaves `cadence` as given, which is how tests and any caller without a power source run.
    private let power: PowerMonitor?
    private let state = Mutex(State())
    private let focus = Mutex<(url: URL, at: Date)?>(nil)
    /// The screen digest and the stuck signal: what wave-two consumers read and subscribe to.
    public let digest: DigestService

    /// `home` is the app's data home; the store already knows its folder, so it is kept only for the contract. `away` answers why the Mac is
    /// locked or asleep, or nil.
    public convenience init(store: TimelineStore, home: RickHome, settings: @escaping @Sendable () -> RickSettings, away: @escaping @Sendable () -> String?) {
        self.init(store: store, sources: .system, power: PowerMonitor(), settings: settings, away: away)
    }

    init(store: TimelineStore, sources: CaptureSources, cadence: CaptureCadence = .standard, power: PowerMonitor? = nil, digestModel: any DigestModel = AppleDigestModel(),
         digestLimits: DigestLimits = .standard, settings: @escaping @Sendable () -> RickSettings, away: @escaping @Sendable () -> String?) {
        self.digest = DigestService(store: store, model: digestModel, settings: settings, power: { power?.state ?? PowerState() }, now: sources.now, limits: digestLimits)
        self.store = store
        self.sources = sources
        self.cadence = cadence
        self.power = power
        self.settings = settings
        self.away = away
    }

    /// Starts maintenance, and capturing unless Time Travel is off or paused. Does nothing for what already runs, or after `shutdown()`.
    public func start() {
        let s = settings(), tuned = tunedCadence(for: s)
        state.withLock { state in
            guard !state.closed else { return }
            state.tuned = tuned
            if state.maintenance == nil {
                state.maintenance = Task.detached(priority: .utility) { await self.maintain() }
                power?.start { [weak self] in self?.retune() }
            }
            if state.digesting == nil, s.timelineDigest { state.digesting = digestLoop() }
            guard s.timelineEnabled, !s.timelinePaused, state.run == nil else { return }
            state.lapsed = false
            let engine = CaptureEngine(store: store, sources: sources, settings: settings, away: away, cadence: tuned, onPermission: { [weak self] lapsed in
                self?.state.withLock { $0.lapsed = lapsed }
            }, onFocus: { [weak self] address in
                self?.focus.withLock { $0 = address.flatMap(URL.init(string:)).map { ($0, Date()) } }
            }, onText: { [weak self] frame in self?.digest.observe(frame) }, retuned: { [weak self] in self?.state.withLock(\.tuned) ?? tuned })
            let previous = state.last, since = state.pausedSince
            state.pausedSince = nil
            let task = Task {
                await previous?.value
                await engine.run(pausedSince: since)
            }
            state.run = Run(engine: engine, task: task)
            state.last = task
        }
    }

    private func digestLoop() -> Task<Void, Never> {
        RickLog.info("Screen digest loop started")
        return Task.detached(priority: .utility) { await self.digest.run() }
    }

    /// Flushes, closes the open segment and stops every monitor and timer, then cancels maintenance (an encode in flight aborts between frames).
    /// Returns when all of it is gone, or after `cadence.stopLimit` seconds if a capture or encode is stuck; whatever is left is cancelled and ends with the process.
    /// `start()` or `apply()` can bring it back; use `shutdown()` to stop for good.
    public func stop() async {
        power?.stop()
        let (last, maintenance, digesting) = state.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
            state.run?.task.cancel()
            state.run = nil
            let (maintenance, digesting) = (state.maintenance, state.digesting)
            maintenance?.cancel()
            digesting?.cancel()
            state.maintenance = nil
            state.digesting = nil
            return (state.last, maintenance, digesting)
        }
        digest.resetStuck()
        if !(await Self.finish([last, maintenance, digesting].compactMap { $0 }, within: cadence.stopLimit)) {
            RickLog.error("Time Travel did not stop within \(cadence.stopLimit) seconds; the rest is left to end with the process")
        }
    }

    /// Waits for `tasks`, at most `limit` seconds. False means some were still running. Awaiting a task ignores cancellation, so the wait is raced rather than cancelled.
    private static func finish(_ tasks: [Task<Void, Never>], within limit: TimeInterval) async -> Bool {
        let (results, out) = AsyncStream<Bool>.makeStream()
        let waiter = Task { for task in tasks { await task.value }; out.yield(true) }
        let timer = Task { try? await Task.sleep(for: .seconds(limit)); out.yield(false) }
        defer { waiter.cancel(); timer.cancel() }
        return await results.first { _ in true } ?? false
    }

    /// Stops everything, permanently: later `start()` and `apply()` calls do nothing, and the database is closed, so the timeline folder can be erased
    /// without anything writing into it again. Safe to call twice. Create a new service to capture again.
    public func shutdown() async {
        state.withLock { $0.closed = true }
        await stop()
        digest.finish()
        try? await store.database.close()
    }

    /// Settings changed: starts or stops the loop to match, or re-checks exclusions while it runs, and applies the retention right away.
    public func apply() {
        guard !state.withLock(\.closed) else { return }
        retune()
        Task.detached(priority: .utility) { await self.retention() }
        let s = settings()
        RickLog.info("Time Travel settings applied: enabled \(s.timelineEnabled), paused \(s.timelinePaused), keeping \(s.timelineRetentionDays) days")
        state.withLock { state in
            if !s.timelineDigest { state.digesting?.cancel(); state.digesting = nil }
            else if state.digesting == nil, state.maintenance != nil { state.digesting = digestLoop() }
        }
        if s.timelineEnabled, !s.timelinePaused {
            let engine = state.withLock { $0.run?.engine }
            if let engine { Task { await engine.settingsChanged() } } else { start() }
            return
        }
        state.withLock { state in
            guard let run = state.run else { return }
            state.pausedSince = s.timelineEnabled ? sources.now() : nil
            run.task.cancel()
            state.run = nil
        }
    }

    // MARK: Power

    private func tunedCadence(for s: RickSettings) -> CaptureCadence {
        power.map { cadence.tuned(for: s.timelinePowerProfile, state: $0.state) } ?? cadence
    }

    /// The power source, Low Power Mode, thermal state or the profile setting changed: the capture loop and compaction take the new cadence when it differs.
    /// Never waits on the main actor, so a notification on any thread may call it.
    private func retune() {
        let tuned = tunedCadence(for: settings())
        let engine = state.withLock { state -> CaptureEngine? in
            guard !state.closed, state.tuned != tuned else { return nil }
            state.tuned = tuned
            return state.run?.engine
        }
        if let engine { Task { await engine.retune() } }
    }

    // MARK: Deletion

    /// Deletes everything captured in `interval`, rows and files, with capture held back so it never writes into what is going.
    @discardableResult
    public func delete(in interval: DateInterval) async throws -> RetentionReport {
        try await withCaptureHeld { try await store.delete(in: interval) }
    }

    /// Deletes one segment with its frames and files, with capture held back.
    @discardableResult
    public func deleteSegment(_ id: Int64) async throws -> RetentionReport {
        try await withCaptureHeld { try await store.deleteSegment(id) }
    }

    /// Runs `work` once the capture under way has finished and its segments are closed; capture goes on after.
    private func withCaptureHeld<T>(_ work: () async throws -> T) async rethrows -> T {
        let engine = state.withLock { $0.run?.engine }
        await engine?.suspend()
        defer { if let engine { Task { await engine.resume() } } }
        return try await work()
    }

    // MARK: Status

    /// The address in the window in front at the latest capture, nil when it had none or that was over two idle intervals ago. Reads memory only, so any thread may call it.
    public func focusedURL() -> URL? {
        focus.withLock { $0.flatMap { Date().timeIntervalSince($0.at) <= cadence.idleInterval * 2 ? $0.url : nil } }
    }

    /// What the service is doing now, from the settings, the lock state and what the running capture last found. Cheap, so any task may poll it.
    public func status() -> TimelineStatus {
        let s = settings()
        guard s.timelineEnabled else { return .off }
        guard !s.timelinePaused else { return .paused }
        if let reason = away() { return .away(reason) }
        return state.withLock(\.lapsed) ? .permissionMissing : .capturing
    }

    /// The status now, then each change, checked every `interval`, until the consumer stops iterating. O(1) per check.
    public func statusUpdates(every interval: Duration = .seconds(1)) -> AsyncStream<TimelineStatus> {
        AsyncStream { continuation in
            let task = Task {
                var last: TimelineStatus?
                while !Task.isCancelled {
                    let now = status()
                    if now != last { continuation.yield(now); last = now }
                    try? await Task.sleep(for: interval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Maintenance

    /// Sweeps leftovers, then every `compactEvery` seconds folds old stills into chunks, and every `retentionEvery` applies retention and embeds
    /// segments that lack a vector (a full scan, so not per cycle), until cancelled.
    private func maintain() async {
        _ = try? await store.removeOrphanChunks()
        let retentionCycle = max(1, Int(cadence.retentionEvery / cadence.compactEvery))
        var cycle = 0
        var skip = Set<Int64>()
        while !Task.isCancelled {
            if cycle % retentionCycle == 0 {
                await retention()
                await backfill()
            }
            while !Task.isCancelled {
                let tuned = state.withLock(\.tuned)
                guard let done = try? await ChunkEncoder(store: store, cadence: tuned).compact(olderThan: sources.now().addingTimeInterval(-cadence.compactAge), skip: &skip), done > 0 else { break }
                if tuned.compactRest > 0 { try? await Task.sleep(for: .seconds(tuned.compactRest)) }
            }
            cycle += 1
            do { try await Task.sleep(for: .seconds(cadence.compactEvery)) } catch { return }
        }
    }

    private func retention() async {
        do {
            let report = try await store.enforceRetention(days: settings().timelineRetentionDays, now: sources.now())
            if report != RetentionReport() { RickLog.info("Time Travel retention removed \(report.frames) frames, \(report.segments) segments, \(report.chunks) chunks") }
        } catch { RickLog.error("Time Travel retention failed: \(error.localizedDescription)") }
    }

    /// Embeds closed segments that have no vector for the current model: the ones left by a crash or a model change.
    func backfill() async {
        guard let embedder = store.embedder else { return }
        var failed = Set<Int64>()
        while !Task.isCancelled, let found = try? await store.segmentsMissingVector(revision: embedder.revision, limit: cadence.backfillBatch + failed.count) {
            let batch = found.filter { !failed.contains($0.id) }.prefix(cadence.backfillBatch)
            if batch.isEmpty { return }
            let vectors = await Task.detached(priority: .utility) { batch.map { ($0.id, embedder.unitVector(for: $0.digest)) } }.value
            for (id, vector) in vectors {
                if let vector { try? await store.setVector(segmentID: id, revision: embedder.revision, vector: vector) } else { failed.insert(id) }
            }
        }
    }
}
