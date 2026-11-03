import Accelerate
import AVFoundation
import FluidAudio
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

/// One run of speech on its own audio engine, so a late finish of a cut-off one cannot touch the next.
/// Lines are scheduled back to back on one player node, so they play without a gap, and a line is made while the ones before it play.
@MainActor @Observable
private final class Playback {
    struct Unplayable: Error {}
    private static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(PocketTtsConstants.audioSampleRate), channels: 1, interleaved: false)!
    /// Audio held back before the first sound so a slow step between pieces does not leave a gap.
    private static let lead = PocketTtsConstants.audioSampleRate / 4
    /// How much audio may wait unplayed before the next line is made, which bounds the memory a long reply holds.
    private static let ahead = PocketTtsConstants.audioSampleRate * 4
    /// The meter reads this many decibels below full scale as 0 and the top of this range as 1, which is where speech sits.
    private static let floorDecibels: Float = -50
    private static let rangeDecibels: Float = 40

    /// How loud the speakers are, smoothed, from 0 to 1.
    private(set) var level: Float = 0
    /// Samples handed over so far, so a line that gave none can be told from one that did.
    @ObservationIgnored private(set) var fed = 0
    private let audio = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    @ObservationIgnored private var pending: [Float] = []
    @ObservationIgnored private var queued = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var tail: CheckedContinuation<Void, Never>?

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
        guard started, !stopped, let end = buffer(of: [0]) else { return }
        // The async overload of scheduleBuffer returns at once on macOS 27, so the handler form is used.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            tail = done
            node.scheduleBuffer(end, completionCallbackType: .dataPlayedBack) { [weak self] _ in Task { @MainActor in self?.release() } }
        }
    }

    func stop() {
        stopped = true
        if started {
            audio.mainMixerNode.removeTap(onBus: 0)
            node.stop()
            audio.stop()
        }
        level = 0
        release()
    }

    private func release() {
        let waiting = tail
        tail = nil
        waiting?.resume()
    }

    private func flush() throws {
        guard !pending.isEmpty, !stopped else { return }
        guard let chunk = buffer(of: pending) else { throw Unplayable() }
        pending.removeAll(keepingCapacity: true)
        if !started {
            audio.attach(node)
            try audio.connectNode(node, to: audio.mainMixerNode, format: Self.format)
            // A meter that cannot be installed must not silence the voice.
            _ = try? audio.mainMixerNode.__installTap(onBus: 0, bufferSize: 1024, format: nil, error: ()) { [weak self] buffer, _ in
                let rms = Self.rms(buffer)
                Task { @MainActor in self?.measure(rms) }
            }
            try audio.start()
            try node.playAudio()
            started = true
        }
        let frames = Int(chunk.frameLength)
        queued += frames
        node.scheduleBuffer(chunk, completionCallbackType: .dataPlayedBack) { [weak self] _ in Task { @MainActor in self?.queued -= frames } }
    }

    private func measure(_ rms: Float) {
        guard !stopped else { return }
        let heard = rms > 0 ? min(max((20 * log10(rms) - Self.floorDecibels) / Self.rangeDecibels, 0), 1) : 0
        level += (heard - level) * (heard > level ? 0.6 : 0.25)
        if level < 0.01 { level = 0 }
    }

    private nonisolated static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var result: Float = 0
        vDSP_rmsqv(samples, 1, &result, vDSP_Length(buffer.frameLength))
        return result
    }

    private func buffer(of samples: [Float]) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(samples.count)), let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        return buffer
    }
}

/// Speaks with the downloaded neural voice, and with `fallback` whenever that voice is off, missing, or gives no sound for a line.
/// Queued lines are made one after another into one playback, each while the one before it plays; `stop` cuts the playback and the line being made at once.
@MainActor @Observable
final class NeuralSpeechOutput: SpeechOutput {
    private let fallback: any SpeechOutput
    private let engine: any NeuralVoiceEngine
    private let ready: () -> Bool
    private let idleLimit: Duration
    /// Lines waiting to be made, in order.
    @ObservationIgnored private var lines: [String] = []
    /// True once the run has handed its remaining lines to `fallback`, so later ones go there too.
    @ObservationIgnored private var fellBack = false
    @ObservationIgnored private var idle: Task<Void, Never>?
    private var run: Task<Bool, Never>?
    private var playback: Playback?

    var isSpeaking: Bool { run != nil || fallback.isSpeaking }
    var level: Float { max(playback?.level ?? 0, fallback.level) }

    init(fallback: any SpeechOutput, engine: any NeuralVoiceEngine, idleLimit: Duration = .seconds(60), ready: @escaping () -> Bool) {
        self.fallback = fallback
        self.engine = engine
        self.idleLimit = idleLimit
        self.ready = ready
    }

    convenience init(model: NeuralVoiceModel, enabled: @escaping () -> Bool) {
        self.init(fallback: SpeechSynthesizerOutput(), engine: PhononEngine(pack: model.pack), ready: { enabled() && model.isInstalled })
        model.onRemove = { [weak self] in self?.unload() }
    }

    func speak(_ text: String) async -> Bool {
        stop()
        enqueue(text)
        return await drained()
    }

    /// A run that has begun keeps every later line, and so does the system voice while it is still talking, so the two voices never overlap.
    func enqueue(_ text: String) {
        if fellBack || run == nil && (!ready() || fallback.isSpeaking) { return fallback.enqueue(text) }
        lines.append(text)
        if run == nil { start() }
    }

    func drained() async -> Bool {
        guard let run else { return await fallback.drained() }
        return await run.value
    }

    func stop() {
        run?.cancel()
        run = nil
        lines = []
        fellBack = false
        playback?.stop()
        playback = nil
        fallback.stop()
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
        let mine = Playback()
        playback = mine
        run = Task { await play(mine) }
    }

    /// False when cut off. A line that gives no sound, and every line after it, goes to the system voice once what was made has played.
    private func play(_ mine: Playback) async -> Bool {
        defer {
            mine.stop()
            if playback === mine {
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
                do {
                    try await mine.room()
                    try await engine.speak(text) { try mine.push($0) }
                } catch {
                    guard !Task.isCancelled else { return false }
                    RickLog.error("The natural voice could not speak: \(error.localizedDescription)")
                }
                if mine.fed == before { unmade = [text] + lines; lines = [] }
            }
            do { try await mine.finish() } catch {
                guard !Task.isCancelled else { return false }
                RickLog.error("The natural voice could not play: \(error.localizedDescription)")
            }
        } while !lines.isEmpty && unmade.isEmpty
        guard !Task.isCancelled else { return false }
        guard !unmade.isEmpty else { return true }
        fellBack = true
        for line in unmade { fallback.enqueue(line) }
        var said = true
        repeat { said = await fallback.drained() } while said && fallback.isSpeaking && !Task.isCancelled
        return said && !Task.isCancelled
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
