import AVFoundation
import RChat

/// Speaks with the system voices, which run on this Mac: no network, no permission prompt.
@MainActor
final class SpeechSynthesizerOutput: NSObject, SpeechOutput, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var finish: CheckedContinuation<Bool, Never>?
    private var current: ObjectIdentifier?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) async -> Bool {
        stop()
        guard !AVSpeechSynthesisVoice.speechVoices().isEmpty else { return false }
        let utterance = AVSpeechUtterance(string: text)
        return await withCheckedContinuation { continuation in
            finish = continuation
            current = ObjectIdentifier(utterance)
            synthesizer.speak(utterance)
        }
    }

    func stop() {
        current = nil
        synthesizer.stopSpeaking(at: .immediate)
        settle(false)
    }

    private func settle(_ finished: Bool) {
        finish?.resume(returning: finished)
        finish = nil
    }

    /// A cancelled utterance reports late, after its replacement began, so each report is matched to the utterance it belongs to.
    private func ended(_ utterance: ObjectIdentifier, finished: Bool) {
        guard current == utterance else { return }
        current = nil
        settle(finished)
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
