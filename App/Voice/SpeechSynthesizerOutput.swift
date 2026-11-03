import AVFoundation
import Observation
import RChat

/// Speaks with the system voices, which run on this Mac: no network, no permission prompt.
/// Lines queue in the synthesizer, which makes the next while the last plays. The system voices give no audio to measure, so `level` pulses with each word spoken and fades between them.
@MainActor @Observable
final class SpeechSynthesizerOutput: NSObject, SpeechOutput, AVSpeechSynthesizerDelegate {
    private static let fade: Float = 0.8
    private static let fadeEvery = Duration.milliseconds(50)

    private(set) var level: Float = 0
    var isSpeaking: Bool { !queued.isEmpty }

    private let synthesizer = AVSpeechSynthesizer()
    private var queued: Set<ObjectIdentifier> = []
    @ObservationIgnored private var waiters: [CheckedContinuation<Bool, Never>] = []
    @ObservationIgnored private var unspeakable = false
    @ObservationIgnored private var fading: Task<Void, Never>?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) async -> Bool {
        stop()
        enqueue(text)
        return await drained()
    }

    func enqueue(_ text: String) {
        guard !AVSpeechSynthesisVoice.speechVoices().isEmpty else { unspeakable = true; return }
        let utterance = AVSpeechUtterance(string: text)
        queued.insert(ObjectIdentifier(utterance))
        synthesizer.speak(utterance)
    }

    func drained() async -> Bool {
        if unspeakable { unspeakable = false; return false }
        guard !queued.isEmpty else { return true }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        unspeakable = false
        queued = []
        settle(false)
        quiet()
    }

    private func settle(_ finished: Bool) {
        let done = waiters
        waiters = []
        for waiter in done { waiter.resume(returning: finished) }
    }

    /// A cancelled utterance reports late, after its replacement began, so each report is matched to the utterance it belongs to.
    private func ended(_ utterance: ObjectIdentifier, finished: Bool) {
        guard queued.remove(utterance) != nil, queued.isEmpty else { return }
        settle(finished)
        if !finished { quiet() }
    }

    private func pulse(wordLength: Int) {
        guard isSpeaking else { return }
        level = max(level, min(1, 0.5 + 0.05 * Float(wordLength)))
        guard fading == nil else { return }
        fading = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.fadeEvery)
                guard let self, !Task.isCancelled else { return }
                level *= Self.fade
                if level < 0.02 { quiet() }
            }
        }
    }

    private func quiet() {
        fading?.cancel()
        fading = nil
        level = 0
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange, utterance: AVSpeechUtterance) {
        let length = characterRange.length
        Task { @MainActor in pulse(wordLength: length) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in ended(id, finished: true) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in ended(id, finished: false) }
    }
}
