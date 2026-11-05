import FluidAudio
import Foundation
import Observation
import RChat
import RHome

/// Generates speech from text, handing each piece of audio to `emit` as it is made.
protocol NeuralVoiceEngine: Sendable {
    func speak(_ text: String, emit: @MainActor @Sendable ([Float]) throws -> Void) async throws
    func unload() async
}

/// Phonon 31M through FluidAudio. Loads from disk on first use and never downloads.
actor PhononEngine: NeuralVoiceEngine {
    private let pack: URL
    private var manager: PocketTtsSmallManager?

    init(pack: URL) { self.pack = pack }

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

    func unload() { manager = nil }

    private func loaded() async throws -> PocketTtsSmallManager {
        if let manager { return manager }
        let fresh = PocketTtsSmallManager(model: NeuralVoiceModel.variant)
        try await fresh.load(from: pack)
        manager = manager ?? fresh
        return manager ?? fresh
    }
}

/// One run of speech on the shared audio engine, which a stopped run lets go of so a late finish of a cut-off one cannot touch the next.
/// Lines are scheduled back to back on the engine's player node, so they play without a gap, and a line is made while the ones before it play.
@MainActor
private final class Playback {
    struct Unplayable: Error {}
    /// Audio held back before the first sound so a slow step between pieces does not leave a gap.
    private static let lead = PocketTtsConstants.audioSampleRate / 4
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
        while queued > Self.ahead { try await Task.sleep(for: .milliseconds(40)) }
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
                RickLog.info("Natural voice: first audio \(Int((ContinuousClock.now - created) / .milliseconds(1))) ms after the first line was queued\(tag?.suffix ?? "")")
            }
        }
        let frames = Int(chunk.frameLength)
        queued += frames
        audio.play(chunk) { [weak self] in self?.queued -= frames }
    }
}

/// Speaks with the downloaded neural voice, and with `fallback` whenever that voice is off, missing, or gives no sound for a line.
/// Queued lines are made one after another into one playback, each while the one before it plays; `stop` cuts the playback and the line being made at once.
@MainActor @Observable
final class NeuralSpeechOutput: SpeechOutput {
    private let fallback: any SpeechOutput
    private let engine: any NeuralVoiceEngine
    private let audio: VoiceAudioEngine
    private let ready: () -> Bool
    private let idleLimit: Duration
    /// Lines waiting to be made, in order.
    @ObservationIgnored private var lines: [String] = []
    /// True once the run has handed its remaining lines to `fallback`, so later ones go there too.
    @ObservationIgnored private var fellBack = false
    @ObservationIgnored private var idle: Task<Void, Never>?
    private var run: Task<Bool, Never>?
    private var playback: Playback?
    @ObservationIgnored private var pace = SpeechPace()
    @ObservationIgnored private var picker = VoicePicker()
    /// A line this voice made in the current playback: its words, and the samples it spans. `end` is nil while the line is being made.
    private struct Span { let words: Int; let start: Int; var end: Int? }
    @ObservationIgnored private var spans: [Span] = []
    /// Words this voice was given, and how many of them were heard by the time a playback ended or was cut. Lines handed to `fallback` count there instead.
    @ObservationIgnored private var queuedWords = 0
    @ObservationIgnored private var heardWords = 0.0

    var isSpeaking: Bool { run != nil || fallback.isSpeaking }
    var level: Float { max(playback?.level ?? 0, fallback.level) }
    var levelIsLoudness: Bool { playback != nil && !fellBack || fallback.levelIsLoudness }
    var wordsPerSecond: Double { fellBack || !ready() ? fallback.wordsPerSecond : pace.wordsPerSecond }
    var wordsSpoken: (queued: Int, heard: Double)? {
        let other = fallback.wordsSpoken ?? (0, 0)
        return (queuedWords + other.queued, heardWords + heardInPlayback + other.heard)
    }

    /// Words of the lines made so far that have played. A line still being made is taken to last as long as its words take at the pace of this voice. O(lines in the playback).
    private var heardInPlayback: Double {
        guard let playback else { return 0 }
        let played = playback.played
        var words = 0.0
        for span in spans {
            let length = span.end.map { $0 - span.start } ?? max(playback.fed - span.start, Int(Double(span.words) / pace.wordsPerSecond * Double(PocketTtsConstants.audioSampleRate)))
            guard length > 0 else { continue }
            words += Double(span.words) * min(1, Double(max(0, played - span.start)) / Double(length))
            if played < span.start + length { break }
        }
        return words
    }

    init(fallback: any SpeechOutput, engine: any NeuralVoiceEngine, audio: VoiceAudioEngine, idleLimit: Duration = .seconds(60), ready: @escaping () -> Bool) {
        self.fallback = fallback
        self.engine = engine
        self.audio = audio
        self.idleLimit = idleLimit
        self.ready = ready
    }

    convenience init(model: NeuralVoiceModel, audio: VoiceAudioEngine, enabled: @escaping () -> Bool) {
        self.init(fallback: SpeechSynthesizerOutput(audio: audio), engine: PhononEngine(pack: model.pack), audio: audio, ready: { enabled() && model.isInstalled })
        model.onRemove = { [weak self] in self?.unload() }
    }

    func speak(_ text: String) async -> Bool {
        stop()
        enqueue(text)
        return await drained()
    }

    /// A run that has begun keeps every later line, and so does the system voice while it is still talking, so the two voices never overlap.
    func enqueue(_ text: String) {
        if fellBack || run == nil && (!ready() || fallback.isSpeaking || !speaks(text)) { return fallback.enqueue(text) }
        lines.append(text)
        queuedWords += WordPacer.wordCount(text)
        if run == nil { start() }
    }

    func drained() async -> Bool {
        guard let run else { return await fallback.drained() }
        return await run.value
    }

    func prewarm() { audio.prewarm() }

    func duck(_ on: Bool) {
        audio.duck(on)
        fallback.duck(on)
    }

    func stop() {
        run?.cancel()
        run = nil
        lines = []
        spans = []
        heardWords = Double(queuedWords)
        fellBack = false
        playback?.stop()
        playback = nil
        fallback.stop()
        duck(false)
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

    /// False when cut off. A line that gives no sound, and every line after it, goes to the system voice once what was made has played.
    private func play(_ mine: Playback) async -> Bool {
        defer {
            mine.stop()
            if playback === mine {
                spans = []
                heardWords = Double(queuedWords)
                playback = nil
                run = nil
                fellBack = false
                releaseWhenIdle()
            }
        }
        var unmade: [String] = []
        repeat {
            while unmade.isEmpty, !lines.isEmpty {
                let text = lines.removeFirst()
                let before = mine.fed
                guard speaks(text) else { unmade = [text] + lines; lines = []; break }
                do {
                    try await mine.room()
                    spans.append(Span(words: WordPacer.wordCount(text), start: before, end: nil))
                    try await engine.speak(text) { try mine.push($0) }
                    pace.observe(words: WordPacer.wordCount(text), over: Double(mine.fed - before) / Double(PocketTtsConstants.audioSampleRate))
                } catch {
                    guard !Task.isCancelled else { return false }
                    RickLog.error("The natural voice could not speak: \(error.localizedDescription)")
                }
                if playback === mine, !spans.isEmpty { spans[spans.count - 1].end = mine.fed }
                if mine.fed == before { unmade = [text] + lines; lines = [] }
            }
            do {
                // Lines that arrive while the audio plays are made at once, so the next one is ready before the last ends.
                while mine.isPlaying, lines.isEmpty { try await Task.sleep(for: .milliseconds(40)) }
                if lines.isEmpty { try await mine.finish() }
            } catch {
                guard !Task.isCancelled else { return false }
                RickLog.error("The natural voice could not play: \(error.localizedDescription)")
            }
        } while !lines.isEmpty && unmade.isEmpty
        guard !Task.isCancelled else { return false }
        guard !unmade.isEmpty else { return true }
        fellBack = true
        queuedWords -= unmade.reduce(0) { $0 + WordPacer.wordCount($1) }
        for line in unmade { fallback.enqueue(line) }
        var said = true
        repeat { said = await fallback.drained() } while said && fallback.isSpeaking && !Task.isCancelled
        return said && !Task.isCancelled
    }

    /// True when the natural voice speaks the language `text` is written in. A line in another language goes to the system voice, which has voices for it.
    private func speaks(_ text: String) -> Bool {
        picker.target(for: text).map { NeuralVoiceModel.languages.contains(VoicePicker.code($0)) } ?? true
    }

    private func releaseWhenIdle() {
        idle?.cancel()
        idle = Task { [engine, idleLimit] in
            try? await Task.sleep(for: idleLimit)
            guard !Task.isCancelled else { return }
            await engine.unload()
        }
    }
}
