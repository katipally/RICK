@preconcurrency import AVFoundation
import Accelerate

/// `AVAudioEngine` behind `AudioGraph`. Everything touches the engine on one serial queue, so calls keep their order and starting, which takes up to a second with voice processing, never blocks the main actor.
final class AudioHardware: AudioGraph, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.rick.voice.audio", qos: .default)
    private let playbackFormat: AVAudioFormat
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var observer: NSObjectProtocol?
    private var played: (@Sendable (UInt64) -> Void)?

    init(playbackFormat: AVAudioFormat) { self.playbackFormat = playbackFormat }

    func start(voiceProcessing: Bool, hooks: AudioHooks) async throws -> AVAudioFormat? {
        try await withCheckedThrowingContinuation { done in
            queue.async { done.resume(with: Result { try self.build(voiceProcessing: voiceProcessing, hooks: hooks) }) }
        }
    }

    func stop() async {
        await withCheckedContinuation { done in
            queue.async { self.teardown(); done.resume() }
        }
    }

    func schedule(_ buffer: AVAudioPCMBuffer, token: UInt64) {
        queue.async {
            guard let player = self.player, let played = self.played else { return }
            // The async overload of scheduleBuffer returns at once on macOS 27, so the handler form is used.
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable _ in played(token) }
        }
    }

    func cancelScheduled() {
        queue.async {
            guard let player = self.player else { return }
            player.stop()
            try? player.playAudio()
        }
    }

    func setVolume(_ volume: Float) {
        queue.async { self.engine?.mainMixerNode.outputVolume = volume }
    }

    private func build(voiceProcessing: Bool, hooks: AudioHooks) throws -> AVAudioFormat? {
        teardown()
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        var watcher: NSObjectProtocol?
        do {
            // Voice processing has to be on before any node is connected or any format is read.
            if hooks.input != nil, voiceProcessing {
                let input = engine.inputNode
                try input.setVoiceProcessingEnabled(true)
                input.isVoiceProcessingBypassed = false
                // Other apps' audio is ducked as little as the system allows.
                input.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: true, duckingLevel: .min)
            }
            engine.attach(player)
            try engine.connectNode(player, to: engine.mainMixerNode, format: playbackFormat)
            let delivered = try tapInput(of: engine, voiceProcessing: voiceProcessing, hooks: hooks)
            // A meter that cannot be installed must not silence the voice.
            _ = try? engine.mainMixerNode.__installTap(onBus: 0, bufferSize: 1024, format: nil, error: ()) { @Sendable buffer, _ in hooks.level(Self.rms(buffer)) }
            watcher = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in hooks.changed() }
            engine.prepare()
            try engine.start()
            try player.playAudio()
            self.engine = engine
            self.player = player
            played = hooks.played
            observer = watcher
            return delivered
        } catch {
            if let watcher { NotificationCenter.default.removeObserver(watcher) }
            engine.stop()
            throw error
        }
    }

    /// Taps the microphone and hands every buffer on as mono. With voice processing the input has several channels that carry the same processed signal, so channel 0 alone is the microphone,
    /// and one reused buffer keeps the tap from allocating.
    private func tapInput(of engine: AVAudioEngine, voiceProcessing: Bool, hooks: AudioHooks) throws -> AVAudioFormat? {
        guard let deliver = hooks.input else { return nil }
        let input = engine.inputNode
        let hardware = input.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0,
              let mono = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: 1),
              let scratch = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(hardware.sampleRate)) else { throw VoiceError.noInput }
        if voiceProcessing {
            // The output unit does not initialize with the default connection while voice processing is on, and the input's own channel count would play on the first speaker only.
            guard let stereo = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: 2) else { throw VoiceError.noInput }
            try engine.connectNode(engine.mainMixerNode, to: engine.outputNode, format: stereo)
        }
        try input.__installTap(onBus: 0, bufferSize: 4096, format: hardware, error: ()) { buffer, time in
            guard let source = buffer.floatChannelData?[0], let target = scratch.floatChannelData?[0] else { return }
            let frames = min(buffer.frameLength, scratch.frameCapacity)
            target.update(from: source, count: Int(frames))
            scratch.frameLength = frames
            deliver(scratch, time)
        }
        return mono
    }

    private func teardown() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.stop()
        engine = nil
        player = nil
        played = nil
    }

    private nonisolated static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var result: Float = 0
        vDSP_rmsqv(samples, 1, &result, vDSP_Length(buffer.frameLength))
        return result
    }
}
