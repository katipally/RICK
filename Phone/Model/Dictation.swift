@preconcurrency import AVFoundation
import Foundation
import Observation
import Speech

enum DictationError: LocalizedError {
    case micDenied, speechUnavailable, unsupportedLanguage, noInput, deviceChanged
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .micDenied: "Microphone access is off for Rick. Turn it on in Settings > Rick."
        case .speechUnavailable: "On-device dictation is not available here."
        case .unsupportedLanguage: "This language is not supported for on-device dictation."
        case .noInput: "No microphone is available."
        case .deviceChanged: "The microphone changed. Try again."
        case .captureFailed(let reason): "Rick could not start the microphone: \(reason)"
        }
    }
}

/// Turns the microphone into text on the device. The app never sends audio anywhere.
protocol Listener: Sendable {
    /// Starts capture and reports the sound level of eight slices of each moment, 0 to 1. Asks for the microphone only now, the first time it is needed.
    func start(levels: @escaping @Sendable ([Float]) -> Void) async throws
    /// Ends capture and returns everything heard.
    func stop() async -> String
}

/// Hold to talk: the person holds, Rick listens, and on release the words go where they choose. It shows waves, never the words, until then.
@MainActor @Observable
final class Dictation {
    enum State: Equatable { case idle, preparing, listening, unavailable(String) }

    nonisolated static let bars = 8

    private(set) var state = State.idle
    private(set) var levels = [Float](repeating: 0, count: bars)
    private var starting: Task<Void, Never>?
    private let listener: any Listener

    init(listener: any Listener = DeviceListener()) { self.listener = listener }

    var isHeld: Bool { state == .preparing || state == .listening }

    func begin() {
        guard !isHeld else { return }
        state = .preparing
        let show: @Sendable ([Float]) -> Void = { [weak self] levels in Task { @MainActor in self?.levels = levels } }
        starting = Task {
            do {
                try await listener.start(levels: show)
                if !Task.isCancelled { state = .listening }
            } catch {
                state = .unavailable(error.localizedDescription)
            }
        }
    }

    /// The words heard, or nothing when capture never started. Cancels instead of sending when the person slid away.
    func finish(keep: Bool = true) async -> String {
        await starting?.value
        starting = nil
        guard isHeld else { return "" }
        let heard = await listener.stop()
        state = .idle
        levels = [Float](repeating: 0, count: Self.bars)
        return keep ? heard.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    func dismiss() { if case .unavailable = state { state = .idle } }
}

/// `SpeechAnalyzer` with `SpeechTranscriber`: recognition runs on the phone. The tap runs on a realtime thread, so it captures locals only and shared state sits behind `lock`.
final class DeviceListener: Listener, @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var reader: Task<Void, Never>?
    private var heard = (final: "", volatile: "")
    private static let stopGrace = Duration.seconds(1)

    func start(levels: @escaping @Sendable ([Float]) -> Void) async throws {
        try await Self.permit()
        guard SpeechTranscriber.isAvailable else { throw DictationError.speechUnavailable }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) else { throw DictationError.unsupportedLanguage }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
        if await AssetInventory.status(forModules: [transcriber]) != .installed, let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let converter = try await AnalyzerInputConverter.converter(compatibleWith: [transcriber])
        let (inputs, builder) = AsyncStream<AnalyzerInput>.makeStream()
        lock.withLock { heard = ("", ""); self.analyzer = analyzer; input = builder }
        try await analyzer.start(inputSequence: inputs)
        reader = Task { [self] in
            // A failed recognizer keeps what it had heard; the person sees that text and can retry.
            try? await {
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    lock.withLock { if result.isFinal { heard.final += text; heard.volatile = "" } else { heard.volatile = text } }
                }
            }()
        }

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try session.setActive(true)
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictationError.noInput }
        do {
            try node.__installTap(onBus: 0, bufferSize: 4096, format: format, error: ()) { buffer, time in
                for item in (try? converter.convert(buffer, at: time)) ?? [] { builder.yield(item) }
                if let samples = buffer.floatChannelData?[0] { levels(Self.levels(samples, count: Int(buffer.frameLength))) }
            }
        } catch { throw DictationError.captureFailed(error.localizedDescription) }
        engine.prepare()
        try engine.start()
    }

    func stop() async -> String {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        let (analyzer, input) = lock.withLock { (self.analyzer, self.input) }
        input?.finish()
        // Finishing before any audio arrived leaves the results stream open, so the wait is bounded.
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await analyzer?.finalizeAndFinishThroughEndOfInput() }
            group.addTask { try? await Task.sleep(for: Self.stopGrace) }
            await group.next()
            group.cancelAll()
        }
        reader?.cancel(); reader = nil
        await analyzer?.cancelAndFinishNow()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return lock.withLock { self.analyzer = nil; self.input = nil; return heard.final + heard.volatile }
    }

    /// The mic prompt appears here, the first time the person holds the button, and never at launch.
    private static func permit() async throws {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return
        case .undetermined: if await !AVAudioApplication.requestRecordPermission() { throw DictationError.micDenied }
        default: throw DictationError.micDenied
        }
    }

    /// Eight root-mean-square slices of one buffer, on a 50 dB scale. O(frames).
    static func levels(_ samples: UnsafePointer<Float>, count: Int) -> [Float] {
        let size = max(1, count / Dictation.bars)
        return (0..<Dictation.bars).map { slice in
            let range = (slice * size)..<min(count, (slice + 1) * size)
            guard !range.isEmpty else { return 0 }
            let power = range.reduce(Float(0)) { $0 + samples[$1] * samples[$1] } / Float(range.count)
            return max(0, min(1, (10 * log10(max(power, 1e-10)) + 50) / 50))
        }
    }
}

#if DEBUG
/// RICK_DICTATE=waves holds the mic with moving bars, RICK_DICTATE=denied shows the denied-microphone line, so a simulator run can reach both without a press and hold.
struct PreviewListener: Listener {
    let denied: Bool

    func start(levels: @escaping @Sendable ([Float]) -> Void) async throws {
        if denied { throw DictationError.micDenied }
        levels([0.2, 0.5, 0.9, 0.6, 0.3, 0.7, 0.4, 0.1])
    }

    func stop() async -> String { "" }
}
#endif
