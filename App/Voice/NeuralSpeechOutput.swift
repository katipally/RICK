import AVFoundation
import FluidAudio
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

/// One utterance on its own audio engine, so a late finish of a cut-off one cannot touch the next.
@MainActor
private final class Playback {
    struct Unplayable: Error {}
    private static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(PocketTtsConstants.audioSampleRate), channels: 1, interleaved: false)!
    /// Audio held back before the first sound so a slow step between pieces does not leave a gap.
    private static let lead = PocketTtsConstants.audioSampleRate / 4

    private let audio = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var pending: [Float] = []
    private(set) var started = false

    func push(_ samples: [Float]) throws {
        try Task.checkCancellation()
        pending += samples
        if started || pending.count >= Self.lead { try flush() }
    }

    /// Plays what is left, then returns once the speakers have finished it. Returns at once if stopped.
    func finish() async throws {
        try Task.checkCancellation()
        try flush()
        guard started, let tail = buffer(of: [0]) else { return }
        // The async overload of scheduleBuffer returns at once on macOS 27, so the handler form is used.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            node.scheduleBuffer(tail, completionCallbackType: .dataPlayedBack) { _ in done.resume() }
        }
    }

    func stop() {
        guard started else { return }
        node.stop()
        audio.stop()
    }

    private func flush() throws {
        guard !pending.isEmpty else { return }
        guard let chunk = buffer(of: pending) else { throw Unplayable() }
        pending.removeAll(keepingCapacity: true)
        if !started {
            audio.attach(node)
            try audio.connectNode(node, to: audio.mainMixerNode, format: Self.format)
            try audio.start()
            try node.playAudio()
            started = true
        }
        node.scheduleBuffer(chunk)
    }

    private func buffer(of samples: [Float]) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(samples.count)), let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        return buffer
    }
}

/// Speaks with the downloaded neural voice, and with `fallback` whenever that voice is off, missing, or fails before it makes a sound.
@MainActor
final class NeuralSpeechOutput: SpeechOutput {
    private let fallback: any SpeechOutput
    private let engine: any NeuralVoiceEngine
    private let ready: () -> Bool
    private let idleLimit: Duration
    private var run: Task<Bool, Never>?
    private var playback: Playback?
    private var idle: Task<Void, Never>?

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
        guard ready() else { return await fallback.speak(text) }
        idle?.cancel()
        let job = Task { await play(text) }
        run = job
        let said = await job.value
        if run == job {
            run = nil
            releaseWhenIdle()
        }
        return said
    }

    func stop() {
        run?.cancel()
        run = nil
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

    private func play(_ text: String) async -> Bool {
        let mine = Playback()
        playback = mine
        defer {
            mine.stop()
            if playback === mine { playback = nil }
        }
        do {
            try await engine.speak(text) { try mine.push($0) }
            try await mine.finish()
            if mine.started { return !Task.isCancelled }
        } catch {
            if mine.started || Task.isCancelled { return false }
            RickLog.error("The natural voice could not speak: \(error.localizedDescription)")
        }
        guard !Task.isCancelled else { return false }
        return await fallback.speak(text)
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
