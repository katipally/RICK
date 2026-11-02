import AVFoundation
import Foundation
import Observation
import RCore

/// Says a line and tells whether it was said to its end. A new line replaces the one being said.
@MainActor
protocol Speaking: AnyObject {
    func say(_ text: String) async -> Bool
    func stop()
}

@MainActor
final class Speaker: NSObject, Speaking, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var done: CheckedContinuation<Bool, Never>?

    override init() { super.init(); synthesizer.delegate = self }

    func say(_ text: String) async -> Bool {
        stop()
        return await withCheckedContinuation { finished in
            done = finished
            synthesizer.speak(AVSpeechUtterance(string: text))
        }
    }

    func stop() { synthesizer.stopSpeaking(at: .immediate); finish(false) }

    private func finish(_ completely: Bool) { done?.resume(returning: completely); done = nil }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { Task { @MainActor in finish(true) } }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { Task { @MainActor in finish(false) } }
}

/// One approval answered by voice: Rick reads it back, the person holds the mic and says one word, and an unclear or missing answer is a deny.
@MainActor @Observable
final class VoiceApproval {
    enum Step: Equatable { case idle, reading, ready, listening, heard(String), denied(String) }

    private(set) var step = Step.idle
    let readBack: SpokenText.Line
    private let dictation: Dictation
    private let speaker: any Speaking
    private var heardAll = false

    init(card: ApprovalCard, dictation: Dictation, speaker: any Speaking = Speaker()) { readBack = SpokenText.readBack(tool: card.tool, action: card.action, summary: card.summary, key: "the mic"); self.dictation = dictation; self.speaker = speaker }

    func read() async {
        step = .reading
        heardAll = await speaker.say(readBack.text)
        if step == .reading { step = heardAll ? .ready : .idle }
    }

    func hold() {
        speaker.stop()
        step = .listening
        dictation.begin()
    }

    /// The decision to send, or nil when the person slid away or the mic never worked, and the card stays open.
    func release(cancelled: Bool) async -> Bool? {
        let text = await dictation.finish(keep: !cancelled)
        if cancelled { step = .ready; return nil }
        if case .unavailable = dictation.state { step = .idle; return nil }
        let answer = SpokenAnswer(heard: text)
        let allow = answer == .confirm && heardAll && readBack.complete
        step = allow ? .heard(text) : .denied(answer == .unclear ? "That was not a clear answer. Denied." : answer == .confirm ? "I could not read all of it aloud, so I denied it. Check the screen." : "Denied.")
        return allow
    }
}
