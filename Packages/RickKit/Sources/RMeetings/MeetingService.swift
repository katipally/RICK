import AVFoundation
import Foundation
import RHome
import Synchronization

/// Offers to record meetings, records them, and turns each into a transcript, a summary and offers once it ends.
///
/// The app calls `start()` at launch, `apply()` when settings change, `stop()` when it quits, and shows a prompt for each value of `signals`. Nothing is recorded before
/// `accept`; every meeting asks, and a declined or ignored one is not asked about again until its app lets go of the microphone. While a meeting records, the app keeps
/// a lease on its microphone engine and feeds `micSink`; it watches `recordingState` to know when. System audio is captured here.
public final class MeetingService: Sendable {
    /// Stop after this long without sound on either channel.
    static let silenceLimit: TimeInterval = 15 * 60
    /// Only a recording is watched on a timer, for silence (a 15 minute limit) and the one early system-audio check; whether a call began or ended comes from the detector's signals.
    static let monitorEvery: Duration = .seconds(30)
    /// An unanswered prompt counts as Not now after this long.
    static let promptLife: Duration = .seconds(90)
    /// How long into a meeting a silent system channel under a playing call app is read as a missing grant.
    static let silentTapCheck: TimeInterval = 15
    static let retentionEvery: Duration = .seconds(3_600)
    /// `stop()` waits this long for the files to close; whatever is left ends with the process.
    static let stopLimit: TimeInterval = 5

    private struct Session {
        let record: MeetingRecord
        let mic: MicRecorder
        let system: SystemAudioRecorder?
        var monitor: Task<Void, Never>?
    }

    private struct Pending {
        let prompt: MeetingPrompt
        let expiry: Task<Void, Never>
    }

    private struct State {
        var closed = false
        var consumer: Task<Void, Never>?
        var maintenance: Task<Void, Never>?
        var recovered = false
        var pending: Pending?
        /// An accepted prompt whose files are still opening.
        var starting = false
        var session: Session?
        var pipelines: [String: Task<Void, Never>] = [:]
        /// Meetings between Stop and done, by id, with their titles.
        var processing: [String: String] = [:]
        var subscribers: [UUID: AsyncStream<MeetingRecordingState>.Continuation] = [:]
    }

    public let store: MeetingStore
    /// A prompt to show. Iterate it for the service's whole life.
    public let signals: AsyncStream<MeetingPrompt>
    /// The id of a prompt that no longer applies, because the call ended or nobody answered; the app takes it down.
    public let withdrawn: AsyncStream<UUID>

    private let prompts: AsyncStream<MeetingPrompt>.Continuation
    private let retractions: AsyncStream<UUID>.Continuation
    private let settings: @Sendable () -> RickSettings
    private let summarize: @Sendable (String) async throws -> MeetingSummary
    private let detector: MeetingDetector
    private let state = Mutex(State())
    private let mic = Mutex<MicRecorder?>(nil)

    /// `home` is the app's data home; the store already knows its folder, so it is kept only for the contract. `calendar` answers the events around now (those that
    /// started within the last hour or start within the next day). `focusedURL` is the address of the window in front, nil when unknown, which is the default. `summarize` reads a
    /// transcript, one `[m:ss] Me: words` line per utterance, and returns its summary, action items and memory offers; a long transcript is its to split.
    public convenience init(store: MeetingStore, home: RickHome, settings: @escaping @Sendable () -> RickSettings, calendar: @escaping @Sendable () async -> [UpcomingEvent],
                            focusedURL: @escaping @Sendable () -> URL? = { nil }, summarize: @escaping @Sendable (String) async throws -> MeetingSummary) {
        self.init(store: store, settings: settings, detector: MeetingDetector(calendar: calendar, focusedURL: focusedURL), summarize: summarize)
    }

    init(store: MeetingStore, settings: @escaping @Sendable () -> RickSettings, detector: MeetingDetector, summarize: @escaping @Sendable (String) async throws -> MeetingSummary) {
        self.store = store
        self.settings = settings
        self.summarize = summarize
        self.detector = detector
        (signals, prompts) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        (withdrawn, retractions) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    // MARK: Lifecycle

    /// Starts maintenance, and watching for calls unless Meetings is off. Does nothing for what already runs, or after `shutdown()`.
    public func start() {
        let closed = state.withLock { state -> Bool in
            guard !state.closed else { return true }
            if state.consumer == nil { state.consumer = Task.detached(priority: .utility) { [self] in for await signal in detector.signals { await handle(signal) } } }
            if state.maintenance == nil { state.maintenance = Task.detached(priority: .utility) { [self] in await maintain() } }
            return false
        }
        if !closed, settings().meetingsEnabled {
            detector.start()
            RickLog.info("Meetings is watching for calls")
        }
    }

    /// Closes the recording in progress, if any, and stops watching for calls and every task. Returns when the files are closed, or after `stopLimit` seconds if something is stuck.
    /// A meeting that was still being transcribed is finished at the next `start()`. `start()` or `apply()` can bring the service back; use `shutdown()` to stop for good.
    public func stop() async {
        detector.stop()
        let (maintenance, pipelines, pending) = state.withLock { state -> (Task<Void, Never>?, [Task<Void, Never>], UUID?) in
            let maintenance = state.maintenance
            maintenance?.cancel()
            state.maintenance = nil
            state.recovered = false
            state.pipelines.values.forEach { $0.cancel() }
            return (maintenance, Array(state.pipelines.values), state.pending?.prompt.id)
        }
        if let pending { dismiss(pending, announce: true) }
        let closing = Task { await stopSession(.quit, process: false) }
        if !(await Self.finish([closing, maintenance].compactMap { $0 } + pipelines, within: Self.stopLimit)) {
            RickLog.error("Meetings did not stop within \(Self.stopLimit) seconds; the rest is left to end with the process")
        }
    }

    /// Stops everything, permanently, and closes the database so the meetings folder can be erased without anything writing into it. Safe to call twice.
    public func shutdown() async {
        state.withLock { $0.closed = true }
        await stop()
        detector.finish()
        prompts.finish()
        retractions.finish()
        let subscribers = state.withLock { state in
            defer { state.subscribers = [:] }
            return Array(state.subscribers.values)
        }
        subscribers.forEach { $0.finish() }
        try? await store.database.close()
    }

    /// Settings changed: starts or stops watching to match, and applies the retention right away. Turning Meetings off ends a recording in progress.
    public func apply() {
        guard !state.withLock(\.closed) else { return }
        Task.detached(priority: .utility) { await self.retention() }
        let enabled = settings().meetingsEnabled
        RickLog.info("Meetings settings applied: enabled \(enabled), keeping \(settings().meetingsRetentionDays) days")
        if enabled { start(); return }
        detector.stop()
        let (pending, recording) = state.withLock { ($0.pending?.prompt.id, $0.session != nil) }
        if let pending { dismiss(pending, announce: true) }
        if recording { Task { await stopSession(.manual) } }
    }

    // MARK: Prompts

    /// Starts recording what `prompt` offered. A prompt that was withdrawn, or arrives while another meeting records, does nothing.
    public func accept(_ prompt: MeetingPrompt) async {
        let claimed = state.withLock { state -> Bool in
            guard !state.closed, state.pending?.prompt.id == prompt.id, state.session == nil else { return false }
            state.pending?.expiry.cancel()
            state.pending = nil
            state.starting = true
            return true
        }
        guard claimed else { return }
        do { try await begin(prompt.candidate) } catch {
            RickLog.error("Meeting did not start: \(error.localizedDescription)")
            detector.track(nil)
        }
        state.withLock { $0.starting = false }
    }

    /// Not now. This call is not offered again until its app lets go of the microphone.
    public func decline(_ prompt: MeetingPrompt) {
        dismiss(prompt.id, announce: false)
    }

    /// Ends the recording on the person's say-so. The meeting is then transcribed and summarized in the background.
    public func stopRecording() async {
        await stopSession(.manual)
    }

    /// Runs the steps again on a meeting that failed, from the transcript if it has one and from the audio if not.
    public func retry(_ id: String) async {
        guard let record = try? await store.record(id: id), record.state == .failed, state.withLock({ !$0.closed && $0.pipelines[id] == nil }) else { return }
        let hasLines = ((try? await store.lines(meeting: id))?.isEmpty == false)
        startPipeline(id, title: record.title, from: hasLines ? .summarizing : .transcribing)
    }

    // MARK: Observation

    /// Feed this the buffers of the microphone engine while `recordingState` says `.recording`. Buffers are copied; any other time they are ignored.
    public var micSink: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        { [weak self] buffer, time in self?.mic.withLock { $0 }?.append(buffer, at: time) }
    }

    /// The current state first, then each change.
    public var recordingState: AsyncStream<MeetingRecordingState> {
        let (stream, continuation) = AsyncStream.makeStream(of: MeetingRecordingState.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.subscribers[id] = nil } }
        state.withLock { state in
            state.subscribers[id] = continuation
            continuation.yield(Self.current(state))
        }
        return stream
    }

    private static func current(_ state: State) -> MeetingRecordingState {
        if let session = state.session { return .recording(id: session.record.id, title: session.record.title, since: session.record.started) }
        if let (id, title) = state.processing.first { return .processing(id: id, title: title) }
        return .idle
    }

    private static func publish(_ state: State) {
        let now = current(state)
        state.subscribers.values.forEach { $0.yield(now) }
    }

    // MARK: Detection

    private func handle(_ signal: MeetingSignal) async {
        switch signal {
        case .started(let candidate):
            let prompt = MeetingPrompt(id: UUID(), candidate: candidate)
            var replaced: UUID?
            let offered = state.withLock { state -> Bool in
                guard !state.closed, state.session == nil, !state.starting else { return false }
                if let pending = state.pending {
                    // The call itself outranks the calendar's early offer for it, which recorded every app's sound and ended with the event.
                    guard pending.prompt.candidate.source == .calendar, candidate.source != .calendar else { return false }
                    pending.expiry.cancel()
                    replaced = pending.prompt.id
                }
                let expiry = Task { [weak self] in
                    try? await Task.sleep(for: Self.promptLife)
                    if !Task.isCancelled { self?.dismiss(prompt.id, announce: true) }
                }
                state.pending = Pending(prompt: prompt, expiry: expiry)
                return true
            }
            guard offered else { return }
            detector.track(candidate)
            if let replaced { retractions.yield(replaced) }
            RickLog.info("Meetings offered \(candidate.appName) as a \(candidate.source.rawValue) call")
            prompts.yield(prompt)
        case .ended(let reason):
            if let pending = state.withLock({ $0.pending?.prompt.id }) { dismiss(pending, announce: true) } else { await stopSession(reason) }
        }
    }

    /// Takes down the pending prompt `id`. `announce` tells the app when the service, not the person, did it.
    private func dismiss(_ id: UUID, announce: Bool) {
        let removed = state.withLock { state -> Bool in
            guard state.pending?.prompt.id == id else { return false }
            state.pending?.expiry.cancel()
            state.pending = nil
            return true
        }
        guard removed else { return }
        detector.track(nil)
        if announce { retractions.yield(id) }
    }

    // MARK: Recording

    private func begin(_ candidate: MeetingCandidate) async throws {
        let record = try await store.create(NewMeeting(title: candidate.title, bundleID: candidate.bundleID, eventID: candidate.eventID))
        let origin = HostClock.now(), store = store, id = record.id
        let opened: @Sendable (MeetingAudioFile) -> Void = { file in
            do { try store.addAudioFileBlocking(meeting: id, file) } catch { RickLog.error("Meeting audio file was not recorded: \(error.localizedDescription)") }
        }
        let recorder = MicRecorder(folder: record.folder, origin: origin, opened: opened)
        var system: SystemAudioRecorder?
        var note: String?
        do {
            let tap = try await SystemAudioRecorder.start(bundleID: candidate.bundleID, folder: record.folder, origin: origin, opened: opened)
            system = tap
            if tap.scope == .everything { note = MeetingNote.allSystemAudio }
        } catch {
            RickLog.error("Meeting system audio did not start: \(error.localizedDescription)")
            note = MeetingNote.systemAudioDenied
        }
        if let note { try? await store.setNote(id: id, note) }
        let installed = state.withLock { state -> Bool in
            guard !state.closed else { return false }
            state.session = Session(record: record, mic: recorder, system: system, monitor: nil)
            state.session?.monitor = monitor(id: id, started: record.started, mic: recorder, system: system, target: candidate.bundleID)
            Self.publish(state)
            return true
        }
        guard installed else {
            await recorder.finish()
            await system?.stop()
            do { try await store.finishRecording(id: id, ended: Date(), reason: .quit) } catch { RickLog.error("Meeting \(id) could not be closed at quit: \(RickLog.kind(error), privacy: .public)") }
            return
        }
        mic.withLock { $0 = recorder }
        detector.track(candidate)
    }

    /// Ends the recording, if one is running: closes both channels, then hands the meeting to the pipeline unless `process` is false (a quit leaves it for the next launch).
    private func stopSession(_ reason: MeetingStopReason, process: Bool = true) async {
        let session = state.withLock { state -> Session? in
            guard let session = state.session else { return nil }
            state.session = nil
            state.processing[session.record.id] = session.record.title
            Self.publish(state)
            return session
        }
        guard let session else { return }
        session.monitor?.cancel()
        mic.withLock { $0 = nil }
        detector.track(nil)
        await session.mic.finish()
        await session.system?.stop()
        let id = session.record.id
        do { try await store.finishRecording(id: id, ended: Date(), reason: reason) } catch { RickLog.error("Meeting \(id) could not be marked finished: \(RickLog.kind(error), privacy: .public)") }
        if process { startPipeline(id, title: session.record.title, from: .transcribing) } else {
            state.withLock { state in
                state.processing[id] = nil
                Self.publish(state)
            }
        }
    }

    /// Watches a recording every `monitorEvery`: ends it after `silenceLimit` without sound on either channel, and once, early on, notes a system channel that heard nothing
    /// while the call app was playing (what a missing System Audio grant looks like, since the tap then delivers zeros).
    private func monitor(id: String, started: Date, mic: MicRecorder, system: SystemAudioRecorder?, target: String?) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [weak self] in
            var checkedSystem = false
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.monitorEvery, tolerance: Self.monitorEvery / 5)
                guard let self, !Task.isCancelled else { return }
                let now = Date(), lastSound = max(mic.lastSound, system?.lastSound ?? .distantPast, started)
                if now.timeIntervalSince(lastSound) >= Self.silenceLimit {
                    Task { await self.stopSession(.silence) }
                    return
                }
                guard !checkedSystem, let system, now.timeIntervalSince(started) >= Self.silentTapCheck else { continue }
                checkedSystem = true
                let playing = AudioProcesses.snapshot(inputOnly: false).contains { process in process.isRunningOutput && (target.map { AudioProcesses.belongs(process.bundleID, to: $0) } ?? true) }
                if !system.heardSound, playing { try? await store.setNote(id: id, MeetingNote.systemAudioSilent) }
            }
        }
    }

    // MARK: After the meeting

    private func startPipeline(_ id: String, title: String, from stage: MeetingState) {
        state.withLock { state in
            state.pipelines[id] = Task.detached(priority: .utility) { [self] in await run(id, title: title, from: stage) }
        }
    }

    private func run(_ id: String, title: String, from stage: MeetingState) async {
        state.withLock { state in
            state.processing[id] = title
            Self.publish(state)
        }
        await process(id, from: stage)
        state.withLock { state in
            state.processing[id] = nil
            state.pipelines[id] = nil
            Self.publish(state)
        }
    }

    /// Transcribes (when `stage` is `.transcribing`), summarizes, and stores the summary, action items and memory offers. A step that fails leaves the audio and a note and marks
    /// the meeting failed; a cancelled run leaves it where it was, for the next launch.
    private func process(_ id: String, from stage: MeetingState) async {
        do {
            guard let record = try await store.record(id: id) else { return }
            var lines: [MeetingLine]
            if stage == .transcribing {
                try await store.setState(id: id, .transcribing)
                lines = try await MeetingTranscriber.transcribe(files: try await store.audioFiles(meeting: id), folder: record.folder)
                try await store.replaceLines(meeting: id, lines)
            } else {
                lines = try await store.lines(meeting: id)
            }
            try await store.setState(id: id, .summarizing)
            guard !lines.isEmpty else {
                if record.note == nil { try await store.setNote(id: id, MeetingNote.noSpeech) }
                try await store.setState(id: id, .done)
                return
            }
            try await store.finish(id: id, summary: try await summarize(MeetingTranscriber.text(of: lines)))
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            RickLog.error("Meeting \(id) failed: \(error.localizedDescription)")
            do {
                try await store.setNote(id: id, MeetingNote.failedPrefix + error.localizedDescription)
                try await store.setState(id: id, .failed)
            } catch { RickLog.error("Meeting \(id) could not be marked failed: \(RickLog.kind(error), privacy: .public)") }
        }
    }

    // MARK: Maintenance

    /// Finishes meetings a crash or a quit left behind, one after another, then applies retention every hour until cancelled.
    private func maintain() async {
        if !state.withLock({ let was = $0.recovered; $0.recovered = true; return was }) {
            for record in (try? await store.unfinished()) ?? [] {
                if Task.isCancelled { return }
                guard state.withLock({ $0.session?.record.id != record.id && $0.pipelines[record.id] == nil }) else { continue }
                if record.state == .recording { try? await store.finishRecording(id: record.id, ended: Self.lastWrite(in: record.folder) ?? record.started, reason: .crash) }
                await run(record.id, title: record.title, from: record.state == .summarizing ? .summarizing : .transcribing)
            }
        }
        while !Task.isCancelled {
            await retention()
            do { try await Task.sleep(for: Self.retentionEvery, tolerance: Self.retentionEvery / 10) } catch { return }
        }
    }

    private func retention() async {
        do {
            let removed = try await store.enforceRetention(days: settings().meetingsRetentionDays)
            if removed > 0 { RickLog.info("Meetings retention removed \(removed) meetings") }
        } catch { RickLog.error("Meetings retention failed: \(error.localizedDescription)") }
    }

    private static func lastWrite(in folder: URL) -> Date? {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max()
    }

    /// Waits for `tasks`, at most `limit` seconds. False means some were still running. Awaiting a task ignores cancellation, so the wait is raced rather than cancelled.
    private static func finish(_ tasks: [Task<Void, Never>], within limit: TimeInterval) async -> Bool {
        let (results, out) = AsyncStream<Bool>.makeStream()
        let waiter = Task { for task in tasks { await task.value }; out.yield(true) }
        let timer = Task { try? await Task.sleep(for: .seconds(limit)); out.yield(false) }
        defer { waiter.cancel(); timer.cancel() }
        return await results.first { _ in true } ?? false
    }
}
