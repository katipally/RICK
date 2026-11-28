import AVFoundation
import RCore

/// Reads one message aloud from its menu. One at a time: reading another, or Stop, replaces it. The text is said as Rick says a reply, with code blocks and links shortened and secrets left out.
@MainActor @Observable
final class MessageReader: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = MessageReader()

    /// The message being read, for a menu that offers Stop while it plays.
    private(set) var readingID: String?
    @ObservationIgnored private var current: ObjectIdentifier?
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()

    override private init() {
        super.init()
        synthesizer.delegate = self
    }

    func isReading(_ id: String) -> Bool { readingID == id }

    /// Reads `text` as message `id`, or stops it when that message is the one being read. A message with nothing to say is left alone.
    func toggle(id: String, text: String) {
        if readingID == id { return stop() }
        guard let words = SpokenText.reply(text, limit: .max) else { return }
        stop()
        readingID = id
        let utterance = AVSpeechUtterance(string: words)
        current = ObjectIdentifier(utterance)
        synthesizer.speak(utterance)
    }

    func stop() {
        guard readingID != nil else { return }
        readingID = nil
        current = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let finished = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard current == finished else { return }
            readingID = nil
            current = nil
        }
    }
}
