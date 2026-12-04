import Foundation
import Observation
import RCore

/// Speaks any message of the open thread, for a "Read aloud" menu item. One message at a time: reading another, or a voice conversation starting, replaces it.
/// The text is said as Rick says a reply: code blocks and links shortened, markup, secrets and paths left out. It plays on the speaker or the route in use, in the picked voice and rate.
@MainActor @Observable
final class ReadAloud {
    static let shared = ReadAloud()

    /// The message being read, for a menu that offers Stop while it plays.
    private(set) var readingID: String?
    @ObservationIgnored private let speech = SpeechSynth()
    @ObservationIgnored private var run: Task<Void, Never>?

    func isReading(_ messageID: String) -> Bool { readingID == messageID }

    /// Reads the message `messageID` of `thread`, or stops it when it is the one being read. Does nothing for a message with nothing to say.
    func toggle(messageID: String, in thread: ThreadModel) {
        if readingID == messageID { return stop() }
        speak(messageID: messageID, in: thread)
    }

    func speak(messageID: String, in thread: ThreadModel) {
        guard let row = thread.rows.last(where: { $0.id == messageID }), let text = SpokenText.reply(row.text, limit: .max) else { return }
        stop()
        ReplySpeaker.shared.stop()
        readingID = messageID
        run = Task { [self] in
            guard !Task.isCancelled else { return }
            do { try await VoiceAudio.beginPlayback() } catch {
                if !Task.isCancelled { finish() }
                return
            }
            guard !Task.isCancelled else { return }
            for sentence in Self.sentences(of: text) { speech.enqueue(sentence) }
            _ = await speech.drained()
            guard !Task.isCancelled else { return }
            finish()
        }
    }

    func stop() {
        run?.cancel()
        run = nil
        speech.stop()
        finish()
    }

    private func finish() {
        guard readingID != nil else { return }
        readingID = nil
        VoiceAudio.endPlayback()
    }

    /// A sentence at a time, so the synthesizer starts at once and a stop lands between words. O(length).
    private static func sentences(of text: String) -> [String] {
        var found: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, _ in if let sentence { found.append(sentence) } }
        return found
    }
}
