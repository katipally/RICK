import Foundation
import RHome
import Synchronization

/// What a pass may do. Every value is a ceiling on one pass, so a backlog is worked off over several, never in one burst.
struct DigestLimits: Sendable, Equatable {
    static let standard = DigestLimits()
    static let itemsPerChunk = 5

    /// Seconds between passes, and before the first.
    var every: TimeInterval = 600
    var firstDelay: TimeInterval = 60
    /// Seconds an hour is left alone after it ends, so the segments that ran across its edge are closed and stored.
    var grace: TimeInterval = 300
    /// How far back a first pass reaches. A busier past is not worth the model's time to nudge about.
    var backfill: TimeInterval = 86_400
    var windowsPerPass = 2
    var chunksPerPass = 6
    var chunksPerWindow = 3
    var charactersPerSegment = 6_000
    /// A segment with less screen text than this many characters (video, design tools, games, images) gets its picture described, so search and the digest can see it.
    var captionThinText = 200
    /// Shorter segments are passing windows, not something to describe.
    var captionMinimumSeconds = 10
    var captionsPerWindow = 4
    var captionCharacters = 300
    /// Longest side of the picture decoded for the model, which then fits it to its own budget.
    var captionEdge = 1_280
    /// Items below this are not stored.
    var minimumConfidence = 0.3
    var itemsPerDigest = 20
    var summaryLimit = 600
    var topicsPerDigest = 6
    var appsPerDigest = 5
    /// Passes that may fail on one hour before it is skipped for good.
    var attempts = 3
}

/// A frame's redacted text, as the capture stored it, handed on for the stuck signal.
struct FrameObservation: Sendable, Equatable {
    var segmentID: Int64
    var frameID: Int64
    var bundleID: String
    var appName: String
    var text: String
    var time: Date
}

/// Reads each closed hour of the screen with the on-device model and keeps what it finds, and watches live frames for the same error coming back.
/// Everything stays on this Mac: only text the capture already redacted is read, and the occasional picture of a segment with little text is described, both only by Apple's local model.
///
/// A pass runs while Time Travel and the digest setting are on, the model is available and idle, the power profile is not the saver and the Mac is not hot.
/// It reads hours oldest first from a cursor that moves only when an hour is finished, so a stopped or failed pass resumes where it was and a finished hour is never read twice.
public final class DigestService: Sendable {
    enum Skip: Equatable { case off, modelUnavailable, busy, saver, hot, running, failed }

    enum PassResult: Equatable {
        case skipped(Skip)
        case idle
        case done(windows: Int, items: Int)
    }

    private struct State {
        var running = false
        var failures: [Int64: Int] = [:]
        var subscribers: [UUID: AsyncStream<[DigestItem]>.Continuation] = [:]
        var stuck = StuckDetector()
    }

    private let store: TimelineStore
    private let model: any DigestModel
    private let settings: @Sendable () -> RickSettings
    private let power: @Sendable () -> PowerState
    private let now: @Sendable () -> Date
    private let limits: DigestLimits
    private let ownBundleID: String?
    private let state: Mutex<State>

    init(store: TimelineStore, model: any DigestModel, settings: @escaping @Sendable () -> RickSettings, power: @escaping @Sendable () -> PowerState = { PowerState() },
         now: @escaping @Sendable () -> Date = { Date() }, limits: DigestLimits = .standard, stuck: StuckDetector.Limits = StuckDetector.Limits(), ownBundleID: String? = Bundle.main.bundleIdentifier) {
        self.store = store
        self.model = model
        self.settings = settings
        self.power = power
        self.now = now
        self.limits = limits
        self.ownBundleID = ownBundleID
        state = Mutex(State(stuck: StuckDetector(limits: stuck)))
    }

    // MARK: Reading

    /// The digests whose hour overlaps `interval`, oldest first, each with its items. An hour that held an app excluded since is left out whole: its summary may speak of it.
    public func digests(in interval: DateInterval) async throws -> [ScreenDigest] {
        let allowed = appRule()
        return try await store.digests(in: interval).filter { $0.apps.allSatisfy { allowed($0.bundleID, $0.name) } }.map { var digest = $0; digest.items = shown(digest.items); return digest }
    }

    /// Items whose quote was on screen at or after `since`, newest first, without those of an app excluded since the hour was read. An empty `kinds` means every kind.
    public func items(since: Date, kinds: Set<DigestItem.Kind> = [], minConfidence: Double = 0, limit: Int = 100) async throws -> [DigestItem] {
        shown(try await store.items(since: since, kinds: kinds, minConfidence: minConfidence, limit: limit))
    }

    /// The capture's app rule as it stands now: excluded, sensitive and Rick's own apps fail it.
    private func appRule() -> @Sendable (String, String) -> Bool {
        let s = settings()
        let gate = PrivacyGate(excluded: s.timelineExcludedApps, sensitive: s.sensitiveApps, ownBundleID: ownBundleID)
        return { gate.checkApp(bundleID: $0, name: $1) == .allow }
    }

    private func shown(_ items: [DigestItem]) -> [DigestItem] {
        let allowed = appRule()
        return items.filter { allowed($0.bundleID, $0.appName) }
    }

    /// Each batch of items as it is found: a finished hour's items, or a stuck error with its count. Every call is its own stream, which ends when the consumer stops
    /// iterating. Only items found after the call arrive; read what came before with `items(since:)`. A slow consumer loses the oldest batches past eight.
    public func newItems() -> AsyncStream<[DigestItem]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[DigestItem]>.makeStream(bufferingPolicy: .bufferingNewest(8))
        state.withLock { $0.subscribers[id] = continuation }
        continuation.onTermination = { [weak self] _ in _ = self?.state.withLock { $0.subscribers.removeValue(forKey: id) } }
        return stream
    }

    private func publish(_ found: [DigestItem]) {
        let items = shown(found)
        guard !items.isEmpty else { return }
        let subscribers = state.withLock { Array($0.subscribers.values) }
        subscribers.forEach { $0.yield(items) }
    }

    /// Ends every stream, as when the service shuts down.
    func finish() {
        let subscribers = state.withLock { state in
            defer { state.subscribers = [:] }
            return Array(state.subscribers.values)
        }
        subscribers.forEach { $0.finish() }
    }

    // MARK: Stuck signal

    /// Looks at one frame's text for an error seen again. Cheap and model-free, so the capture may call it per frame. Does nothing while the digest is off.
    func observe(_ frame: FrameObservation) {
        let s = settings()
        guard s.timelineEnabled, s.timelineDigest else { return }
        let signals = state.withLock { $0.stuck.observe(frame.text, bundleID: frame.bundleID, appName: frame.appName, at: frame.time) }
        publish(signals.map { signal in
            DigestItem(id: "stuck-" + TimelineStore.itemID(window: TimelineStore.millis(signal.first), kind: .error, text: signal.bundleID + signal.signature), kind: .error,
                       text: "The same error showed up \(signal.count) times in \(signal.appName).", quote: signal.quote, confidence: 0.8, segmentID: frame.segmentID, frameID: frame.frameID,
                       bundleID: signal.bundleID, appName: signal.appName, time: signal.last, count: signal.count)
        })
    }

    /// Forgets the errors seen so far, as when capture stops.
    func resetStuck() { state.withLock { $0.stuck.reset() } }

    // MARK: Passes

    /// Passes now and then until cancelled.
    func run() async {
        do { try await Task.sleep(for: .seconds(limits.firstDelay)) } catch { return }
        while !Task.isCancelled {
            let result = await runPass()
            switch result {
            case .done(let windows, let items): RickLog.info("Screen digest read \(windows) hours and found \(items) items")
            case .skipped(let reason): RickLog.info("Screen digest pass skipped: \(reason)")
            case .idle: RickLog.info("Screen digest pass found no closed hour to read")
            }
            do { try await Task.sleep(for: .seconds(limits.every)) } catch { return }
        }
    }

    /// One pass: at most `windowsPerPass` closed hours and `chunksPerPass` model calls, oldest first.
    func runPass() async -> PassResult {
        guard state.withLock({ state in
            defer { state.running = true }
            return !state.running
        }) else { return .skipped(.running) }
        defer { state.withLock { $0.running = false } }
        do { return try await pass() } catch {
            if !(error is CancellationError) { RickLog.error("Screen digest pass failed: \(error.localizedDescription)") }
            return .skipped(.failed)
        }
    }

    /// Why the model must not be used now, nil when it may. Checked before every model call, so a chat turn that starts mid-pass is waited out at the next chunk.
    func blocker() -> Skip? {
        let s = settings()
        guard s.timelineEnabled, s.timelineDigest else { return .off }
        guard model.unavailable == nil else { return .modelUnavailable }
        let now = power()
        if now.hot { return .hot }
        if s.timelinePowerProfile.resolved(for: now) == .saver { return .saver }
        return model.isBusy ? .busy : nil
    }

    private func pass() async throws -> PassResult {
        if let reason = blocker() { return .skipped(reason) }
        let now = self.now(), nowMs = TimelineStore.millis(now), window = TimelineStore.digestWindow
        guard let first = try await startingCursor(now: nowMs) else { return .idle }
        let s = settings()
        let gate = PrivacyGate(excluded: s.timelineExcludedApps, sensitive: s.sensitiveApps, ownBundleID: ownBundleID)
        let policy = FrameAttachPolicy(settings: s, ownBundleID: ownBundleID)
        let allowed: @Sendable (String, String, String) -> Bool = { gate.checkApp(bundleID: $0, name: $1) == .allow && gate.checkWindow(bundleID: $0, title: $2, sensitivePane: false) == .allow }
        let budget = model.chunkCharacters
        var (windows, chunksUsed, found) = (0, 0, 0)
        var at = first
        while windows < limits.windowsPerPass, at + window + Int64(limits.grace * 1000) <= nowMs {
            try Task.checkCancellation()
            try await caption(from: at, to: at + window, now: now, settings: s, policy: policy)
            let read = try await store.readDigestWindow(from: at, to: at + window, now: now, maxCharacters: budget * limits.chunksPerWindow, perSegment: limits.charactersPerSegment, allowed: allowed)
            if read.open { break }
            let chunks = Array(DigestGrounding.chunks(of: read.segments, within: budget).prefix(limits.chunksPerWindow))
            if chunks.isEmpty { try await store.advanceDigestCursor(to: at + window); at += window; continue }
            if chunksUsed + chunks.count > limits.chunksPerPass, windows > 0 { break }
            switch try await digest(window: at, read: read, chunks: chunks) {
            case .digest(let new):
                let stored = try await store.saveDigest(new, created: now) ?? []
                publish(stored)
                found += stored.count
                chunksUsed += chunks.count
                windows += 1
            case .empty:
                try await store.advanceDigestCursor(to: at + window)
                chunksUsed += chunks.count
                windows += 1
            case .blocked(let reason):
                return windows > 0 ? .done(windows: windows, items: found) : .skipped(reason)
            case .failed:
                let failures = state.withLock { state in
                    state.failures[at, default: 0] += 1
                    return state.failures[at] ?? 0
                }
                guard failures >= limits.attempts else { return windows > 0 ? .done(windows: windows, items: found) : .skipped(.failed) }
                RickLog.error("Screen digest skipped an hour after \(failures) failed passes")
                try await store.advanceDigestCursor(to: at + window)
                _ = state.withLock { $0.failures.removeValue(forKey: at) }
            }
            at += window
        }
        return windows == 0 ? .idle : .done(windows: windows, items: found)
    }

    /// Describes the picture of up to `captionsPerWindow` closed segments of the window that have little screen text, longest first, and stores what the model says. Each segment is
    /// looked at once: one the privacy rules refuse, or whose picture is gone, is marked as looked at without a model call. Does nothing when captions are off or the model cannot see.
    /// A model error or a blocker ends the step, and the window is read without the captions not yet made. O(segments in the hour), plus a model call per caption.
    private func caption(from: Int64, to: Int64, now: Date, settings s: RickSettings, policy: FrameAttachPolicy) async throws {
        guard s.timelineCaptions, model.seesImages else { return }
        let redactor = Redactor(redactEmails: s.timelineRedactEmails)
        var described = 0
        for (id, text) in try await store.captionCandidates(from: from, to: to, now: now, thinText: limits.captionThinText, minimumSeconds: limits.captionMinimumSeconds) where described < limits.captionsPerWindow {
            try Task.checkCancellation()
            guard !text.contains(Redactor.mask), let frameID = try await store.captionFrame(of: id), let frame = try await store.frame(id: frameID), policy.allows(frame),
                  !ProtectedVideo.plays(bundleID: frame.bundleID, url: frame.url), let image = await FrameImage.decode(frame.image, maxEdge: limits.captionEdge) else {
                try await store.setCaption(id, "")
                continue
            }
            if blocker() != nil { return }
            do {
                let caption = redactor.redact(DigestGrounding.collapse(try await model.caption(image, app: frame.app, title: frame.windowTitle)))
                try await store.setCaption(id, SecretGuard.looksSecret(caption) ? "" : String(caption.prefix(limits.captionCharacters)))
                described += 1
            } catch is CancellationError { throw CancellationError() } catch {
                RickLog.error("Screen digest could not describe a picture: \(error.localizedDescription)")
                return
            }
        }
    }

    /// The window to read next, nil when the screen has nothing from within `backfill`. A first pass starts at the hour of the oldest segment in reach.
    private func startingCursor(now: Int64) async throws -> Int64? {
        let floor = Self.hour(of: now - Int64(limits.backfill * 1000))
        if let cursor = try await store.digestCursor() { return max(cursor, floor) }
        return try await store.firstSegmentStart(from: floor).map(Self.hour)
    }

    private static func hour(of millis: Int64) -> Int64 { millis - millis % TimelineStore.digestWindow }

    private enum Outcome {
        case digest(NewDigest)
        /// Nothing in the hour was worth keeping.
        case empty
        case blocked(Skip)
        case failed
    }

    /// Reads each chunk, merges the summaries and keeps the items whose quote is really in the text.
    private func digest(window: Int64, read: DigestWindowRead, chunks: [DigestChunk]) async throws -> Outcome {
        let span = DateInterval(start: TimelineStore.date(window), duration: Double(TimelineStore.digestWindow) / 1000)
        var reads: [(read: DigestRead, chunk: DigestChunk)] = []
        for chunk in chunks {
            try Task.checkCancellation()
            if let reason = blocker() { return .blocked(reason) }
            do { reads.append((try await model.read(chunk.text, window: span), chunk)) } catch is CancellationError { throw CancellationError() } catch {
                RickLog.error("Screen digest read failed: \(error.localizedDescription)")
                return .failed
            }
        }
        let items = grounded(reads, in: read.segments, window: window)
        let summary = String(try await summary(of: reads.map(\.read.summary)).prefix(limits.summaryLimit))
        guard !summary.isEmpty || !items.isEmpty else { return .empty }
        var seen = Set<String>()
        let topics = reads.flatMap(\.read.topics).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        return .digest(NewDigest(start: window, summary: summary, topics: Array(topics.prefix(limits.topicsPerDigest)), apps: Array(read.apps.prefix(limits.appsPerDigest)), items: items))
    }

    private func summary(of parts: [String]) async throws -> String {
        let parts = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard parts.count > 1 else { return parts.first ?? "" }
        let joined = parts.joined(separator: " ")
        guard joined.count <= model.chunkCharacters, blocker() == nil else { return joined }
        do { return try await model.merge(parts) } catch is CancellationError { throw CancellationError() } catch { return joined }
    }

    /// The items a model may keep: a quote of real screen text (case, accents and spacing aside) in one of the chunk's segments, a sentence that uses that segment's words,
    /// nothing that looks like a secret, and enough confidence. Best first, deduped by id. O(items * segment text).
    func grounded(_ reads: [(read: DigestRead, chunk: DigestChunk)], in segments: [SourceSegment], window: Int64) -> [DigestItem] {
        let byID = Dictionary(segments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var kept: [String: DigestItem] = [:]
        for (read, chunk) in reads {
            for candidate in read.items {
                let text = candidate.text.trimmingCharacters(in: .whitespacesAndNewlines), quote = candidate.quote.trimmingCharacters(in: .whitespacesAndNewlines)
                let confidence = min(max(candidate.confidence, 0), 1)
                guard !text.isEmpty, quote.count <= DigestGrounding.maximumQuote, confidence >= limits.minimumConfidence,
                      !SecretGuard.looksSecret(text), !SecretGuard.looksSecret(quote) else { continue }
                for id in chunk.segments {
                    guard let segment = byID[id], let found = segment.locate(quote), segment.supports(text), !SecretGuard.looksSecret(found.quote) else { continue }
                    let itemID = TimelineStore.itemID(window: window, kind: candidate.kind, text: text)
                    if kept[itemID].map({ $0.confidence >= confidence }) ?? false { break }
                    kept[itemID] = DigestItem(id: itemID, kind: candidate.kind, text: text, quote: found.quote, confidence: confidence, due: Self.day(candidate.due), segmentID: id, frameID: found.frameID,
                                              bundleID: segment.bundleID, appName: segment.appName, time: TimelineStore.date(found.time))
                    break
                }
            }
        }
        return kept.values.sorted { ($0.confidence, $1.id) > ($1.confidence, $0.id) }.prefix(limits.itemsPerDigest).map { $0 }
    }

    /// A `YYYY-MM-DD` as the start of that day here, nil for anything else.
    private static func day(_ text: String) -> Date? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, text.trimmingCharacters(in: .whitespaces).count == 10 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}
