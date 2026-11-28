import FluidAudio
import Foundation
import Observation
import RChat
import RHome

/// Generates speech from text, handing each piece of audio to `emit` as it is made.
protocol NeuralVoiceEngine: Sendable {
    /// Gets the model into memory, or returns at once when it already is. Throws when the model cannot load.
    func load() async throws
    func speak(_ text: String, emit: @MainActor @Sendable ([Float]) throws -> Void) async throws
    func unload() async
}

/// Phonon 31M through FluidAudio. Loads from disk and never downloads. Callers that arrive while it loads share that one load.
actor PhononEngine: NeuralVoiceEngine {
    private let pack: URL
    private var loading: Task<PocketTtsSmallManager, any Error>?
    private var warmed = false

    init(pack: URL) { self.pack = pack }

    func load() async throws {
        let manager = try await loaded()
        guard !warmed else { return }
        warmed = true
        // The first utterance after a load pays for the voice prefill and the first predictions, so a throwaway one runs on key down instead of in front of the reply.
        Task { await Self.warm(manager) }
    }

    private static func warm(_ manager: PocketTtsSmallManager) async {
        guard let session = try? await manager.makeSession(voice: NeuralVoiceModel.voice) else { return }
        session.enqueue("Okay.")
        session.finish()
        do { for try await _ in session.frames { break } } catch {}
        await session.cancel()
    }

    func speak(_ text: String, emit: @MainActor @Sendable ([Float]) throws -> Void) async throws {
        let session = try await loaded().makeSession(voice: NeuralVoiceModel.voice)
        session.enqueue(text)
        session.finish()
        do {
            for try await frame in session.frames {
                try Task.checkCancellation()
                try await emit(frame.samples)
            }
        } catch {
            await session.cancel()
            throw error
        }
        await session.cancel()
    }

    func unload() {
        loading?.cancel()
        loading = nil
        warmed = false
    }

    private func loaded() async throws -> PocketTtsSmallManager {
        if let loading { return try await loading.value }
        let pack = pack
        let task = Task {
            let fresh = PocketTtsSmallManager(model: NeuralVoiceModel.variant)
            try await fresh.load(from: pack)
            return fresh
        }
        loading = task
        do { return try await task.value } catch {
            if loading == task { loading = nil }
            throw error
        }
    }
}

/// One run of speech on the shared audio engine, which a stopped run lets go of so a late finish of a cut-off one cannot touch the next.
/// Lines are scheduled back to back on the engine's player node, so they play without a gap, and a line is made while the ones before it play.
@MainActor
private final class Playback {
    struct Unplayable: Error {}
    /// Audio held back before the first sound so a slow step between pieces does not leave a gap. Not measured.
    private static let lead = PocketTtsConstants.audioSampleRate / 10
    /// How much audio may wait unplayed before the next line is made, which bounds the memory a long reply holds.
    private static let ahead = PocketTtsConstants.audioSampleRate * 4

    /// How loud the speakers are, smoothed, from 0 to 1.
    var level: Float { stopped ? 0 : audio.level }
    /// Samples handed over so far, so a line that gave none can be told from one that did.
    private(set) var fed = 0
    /// Samples the speakers have finished playing.
    var played: Int { fed - queued - pending.count }
    /// True while audio that was handed over has not finished playing.
    var isPlaying: Bool { queued > 0 }
    private let created = ContinuousClock.now
    private let tag = TurnTag.current
    private let audio: VoiceAudioEngine
    private let lease: AudioLease
    private var pending: [Float] = []
    private var queued = 0
    private var started = false
    private var stopped = false
    private var tail: CheckedContinuation<Void, Never>?
    private var change: CheckedContinuation<Void, Never>?

    init(audio: VoiceAudioEngine) {
        self.audio = audio
        lease = audio.acquireSpeaking()
    }

    func push(_ samples: [Float]) throws {
        try Task.checkCancellation()
        pending += samples
        if started || pending.count >= Self.lead { try flush() }
        fed += samples.count
    }

    /// Waits until the audio still to play is short enough for the next line to be made.
    func room() async throws {
        while queued > Self.ahead, !stopped { await untilChange() }
        try Task.checkCancellation()
    }

    /// Suspends until a piece of audio finishes, the playback stops, or `wake` is called. The caller checks its condition again.
    func untilChange() async { await withCheckedContinuation { change = $0 } }

    func wake() {
        let waiting = change
        change = nil
        waiting?.resume()
    }

    /// Plays what is left, then returns once the speakers have finished it. Returns at once if stopped.
    func finish() async throws {
        try Task.checkCancellation()
        try flush()
        guard started, !stopped, let end = audio.buffer(of: [0]) else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            tail = done
            audio.play(end) { [weak self] in self?.release() }
        }
        if audio.failure != nil, !stopped { throw Unplayable() }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        if queued > 0 { audio.cancelPlayback() }
        queued = 0
        lease.release()
        release()
        wake()
    }

    private func release() {
        let waiting = tail
        tail = nil
        waiting?.resume()
    }

    private func flush() throws {
        guard !pending.isEmpty, !stopped else { return }
        guard let chunk = audio.buffer(of: pending) else { throw Unplayable() }
        pending.removeAll(keepingCapacity: true)
        if !started {
            started = true
            Task { [audio, created, tag] in
                await audio.settled()
                RickLog.info("Natural voice: first audio \(Int((ContinuousClock.now - created) / .milliseconds(1))) ms after the first line was queued\(tag?.suffix ?? "", privacy: .public)")
            }
        }
        let frames = Int(chunk.frameLength)
        queued += frames
        audio.play(chunk) { [weak self] in self?.finished(frames) }
    }

    private func finished(_ frames: Int) {
        queued -= frames
        wake()
    }
}

/// Speaks with the downloaded neural voice, the only voice Rick has. A line queued while the model loads waits for it; when the voice is not installed or cannot load, nothing is said.
/// Queued lines are made one after another into one playback, each while the one before it plays; `stop` cuts the playback and the line being made at once.
@MainActor @Observable
final class NeuralSpeechOutput: SpeechOutput {
    private let engine: any NeuralVoiceEngine
    private let audio: VoiceAudioEngine
    private let ready: () -> Bool
    private let busy: () -> Bool
    private let loadFailed: (any Error) -> Void
    private let idleLimit: Duration
    /// Lines waiting to be made, in order.
    @ObservationIgnored private var lines: [String] = []
    /// True when a line was turned away since the last `stop` or `drained`, so `speak` can say it was not heard.
    @ObservationIgnored private var refused = false
    @ObservationIgnored private var idle: Task<Void, Never>?
    private var run: Task<Bool, Never>?
    private var playback: Playback?
    @ObservationIgnored private var pace = SpeechPace()
    /// A line this voice made in the current playback: its words, and the samples it spans. `end` is nil while the line is being made.
    private struct Span { let words: Int; let start: Int; var end: Int? }
    @ObservationIgnored private var spans: [Span] = []
    /// Words this voice was given, and how many of them were heard by the time a playback ended or was cut.
    @ObservationIgnored private var queuedWords = 0
    @ObservationIgnored private var heardWords = 0.0
    @ObservationIgnored private(set) var cuts = 0

    var isSpeaking: Bool { run != nil }
    var level: Float { playback?.level ?? 0 }
    var wordsPerSecond: Double { pace.wordsPerSecond }
    var wordsSpoken: (queued: Int, heard: Double)? { (queuedWords, heardWords + heardInPlayback) }

    /// Words of the lines made so far that have played. A line still being made is taken to last as long as its words take at the pace of this voice. O(lines in the playback).
    private var heardInPlayback: Double {
        guard let playback else { return 0 }
        let played = playback.played
        var words = 0.0
        for span in spans {
            let length = span.end.map { $0 - span.start } ?? max(playback.fed - span.start, Int(Double(span.words) / pace.wordsPerSecond * Double(PocketTtsConstants.audioSampleRate)))
            guard length > 0 else { if span.end != nil, played >= span.start { words += Double(span.words) }; continue }
            words += Double(span.words) * min(1, Double(max(0, played - span.start)) / Double(length))
            if played < span.start + length { break }
        }
        return words
    }

    /// `ready` is true while the voice is installed. `busy` is true while a turn is in flight, which keeps the model loaded past `idleLimit`. `loadFailed` hears why the model could not load.
    init(engine: any NeuralVoiceEngine, audio: VoiceAudioEngine, idleLimit: Duration = .seconds(60), ready: @escaping () -> Bool, busy: @escaping () -> Bool = { false },
         loadFailed: @escaping (any Error) -> Void = { _ in }) {
        self.engine = engine
        self.audio = audio
        self.idleLimit = idleLimit
        self.ready = ready
        self.busy = busy
        self.loadFailed = loadFailed
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.releaseUnderPressure() } }
        pressure.resume()
        self.pressure = pressure
    }

    @ObservationIgnored private var pressure: (any DispatchSourceMemoryPressure)?

    /// The voice model is the largest thing Rick holds, and the next speech loads it again, so a Mac short of memory gets it back while nothing is being said.
    private func releaseUnderPressure() {
        guard run == nil, !busy() else { return }
        idle?.cancel()
        idle = nil
        Task { [engine] in await engine.unload() }
    }

    convenience init(model: NeuralVoiceModel, audio: VoiceAudioEngine, busy: @escaping () -> Bool) {
        self.init(engine: PhononEngine(pack: model.pack), audio: audio, ready: { model.state == .installed }, busy: busy, loadFailed: { model.loadFailed($0) })
        model.onRemove = { [weak self] in self?.unload() }
    }

    func speak(_ text: String) async -> Bool {
        stop()
        enqueue(text)
        return await drained()
    }

    func enqueue(_ text: String) {
        guard ready() else { refused = true; return }
        lines.append(text)
        queuedWords += WordPacer.wordCount(text)
        if run == nil { start() }
        playback?.wake()
    }

    func drained() async -> Bool {
        guard let run else {
            defer { refused = false }
            return !refused
        }
        return await run.value
    }

    /// Loads the model and starts the audio engine for speech that is about to be queued. Costs only memory for a while if speech does not follow.
    func prewarm() {
        audio.prewarm()
        guard ready() else { return }
        if run == nil { releaseWhenIdle() }
        Task { [engine] in try? await engine.load() }
    }

    func stop() {
        cuts += 1
        run?.cancel()
        run = nil
        lines = []
        spans = []
        refused = false
        heardWords = Double(queuedWords)
        playback?.stop()
        playback = nil
    }

    /// Cuts off any speech and frees the model now.
    func unload() {
        stop()
        idle?.cancel()
        idle = nil
        Task { [engine] in await engine.unload() }
    }

    private func start() {
        idle?.cancel()
        let mine = Playback(audio: audio)
        playback = mine
        run = Task { await play(mine) }
    }

    /// False when cut off, or when nothing was heard because the model could not load or made no sound.
    private func play(_ mine: Playback) async -> Bool {
        defer {
            mine.stop()
            if playback === mine {
                spans = []
                heardWords = Double(queuedWords)
                playback = nil
                run = nil
                releaseWhenIdle()
            }
        }
        do { try await engine.load() } catch {
            guard !Task.isCancelled else { return false }
            RickLog.error("The natural voice could not load: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]")
            lines = []
            loadFailed(error)
            return false
        }
        repeat {
            while !lines.isEmpty {
                let text = lines.removeFirst()
                let before = mine.fed
                do {
                    try await mine.room()
                    spans.append(Span(words: WordPacer.wordCount(text), start: before, end: nil))
                    try await engine.speak(text) { try mine.push($0) }
                    pace.observe(words: WordPacer.wordCount(text), over: Double(mine.fed - before) / Double(PocketTtsConstants.audioSampleRate))
                } catch {
                    guard !Task.isCancelled else { return false }
                    RickLog.error("The natural voice could not speak: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]")
                }
                if playback === mine, !spans.isEmpty { spans[spans.count - 1].end = mine.fed }
            }
            do {
                // Lines that arrive while the audio plays are made at once, so the next one is ready before the last ends.
                while mine.isPlaying, lines.isEmpty { await mine.untilChange() }
                try Task.checkCancellation()
                if lines.isEmpty { try await mine.finish() }
            } catch {
                guard !Task.isCancelled else { return false }
                RickLog.error("The natural voice could not play: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]")
            }
        } while !lines.isEmpty
        return !Task.isCancelled && mine.fed > 0
    }

    private func releaseWhenIdle() {
        idle?.cancel()
        idle = Task { [weak self, idleLimit] in
            while !Task.isCancelled {
                try? await Task.sleep(for: idleLimit)
                guard let self, !Task.isCancelled else { return }
                if !busy() { return await engine.unload() }
            }
        }
    }
}
