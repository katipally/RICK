import AVFoundation
import Foundation
import Observation
import RCore

/// What a person said to a read-back. Only a whole utterance that is exactly one approving word approves; "no, confirm" and "yes no" are unclear.
/// The Mac keeps the same grammar in RChat, which links AppKit and so cannot be imported here.
enum SpokenAnswer: Equatable {
    case confirm, deny, unclear

    private static let approving: Set<String> = ["confirm", "yes", "approve"]
    private static let denying: Set<String> = ["deny", "no", "stop", "cancel"]

    init(heard: String) {
        var said = heard.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = said.last, last.isPunctuation || last.isWhitespace { said.removeLast() }
        self = Self.approving.contains(said) ? .confirm : Self.denying.contains(said) ? .deny : .unclear
    }
}

/// What Rick says before it listens for a yes. `complete` is false when anything is too long, looks like a path, link or secret, or belongs to a routine, because then what was heard is
/// not everything that will happen and voice can only deny.
struct ReadBack: Equatable {
    var text: String
    var complete: Bool

    static let limit = 240

    init(_ card: ApprovalCard) {
        let first = card.summary.components(separatedBy: "\n\n").first ?? ""
        let lines = ([card.action] + first.split(whereSeparator: \.isNewline).map(String.init)).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let said = lines.joined(separator: ". ")
        let risky = said.split(separator: " ").contains { $0.contains("/") || $0.contains("://") || $0.count > 24 }
        complete = said.count <= Self.limit && !risky && card.tool != "routines"
        text = complete
            ? said + ". Hold the mic and say confirm, or say deny."
            : String(said.prefix(Self.limit)) + ", and more. I cannot read all of this aloud, so check the screen. Hold the mic and say deny to stop it."
    }

    /// Voice only ever allows once, and only after the whole read-back was heard and was complete. Anything else is a deny.
    func decision(for answer: SpokenAnswer, heardAll: Bool) -> Bool { answer == .confirm && heardAll && complete }
}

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
    let readBack: ReadBack
    private let dictation: Dictation
    private let speaker: any Speaking
    private var heardAll = false

    init(card: ApprovalCard, dictation: Dictation, speaker: any Speaking = Speaker()) { readBack = ReadBack(card); self.dictation = dictation; self.speaker = speaker }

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
        let allow = readBack.decision(for: answer, heardAll: heardAll)
        step = allow ? .heard(text) : .denied(answer == .unclear ? "That was not a clear answer. Denied." : answer == .confirm ? "I could not read all of it aloud, so I denied it. Check the screen." : "Denied.")
        return allow
    }
}
