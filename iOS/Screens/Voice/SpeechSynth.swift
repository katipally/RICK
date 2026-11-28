import AVFoundation
import NaturalLanguage
import Observation
import RChat

/// What the person picked for how Rick sounds, kept on this iPhone.
enum VoicePreferences {
    static let voiceKey = "rick.voice.identifier"
    static let rateKey = "rick.voice.rate"
    /// Slowest and fastest the picker offers; the system's default sits between them.
    static let rates: ClosedRange<Float> = 0.35...0.65

    static var voiceIdentifier: String? {
        UserDefaults.standard.string(forKey: voiceKey).flatMap { $0.isEmpty ? nil : $0 }
    }

    static var rate: Float {
        let stored = UserDefaults.standard.object(forKey: rateKey) as? Double
        return stored.map { min(max(Float($0), rates.lowerBound), rates.upperBound) } ?? AVSpeechUtteranceDefaultSpeechRate
    }
}

/// The voices this iPhone can speak with.
enum VoiceCatalog {
    struct Option: Identifiable, Hashable {
        let id: String
        let name: String
        let quality: AVSpeechSynthesisVoiceQuality
        let isPersonal: Bool
    }

    /// The device's language, as the code voices are matched on.
    static var deviceLanguage: String { Locale.current.language.languageCode?.identifier ?? "en" }

    /// Every voice for the device's language, best first, with a Personal Voice among them once the person allowed it. O(n log n) in the voices installed.
    static func options() -> [Option] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(deviceLanguage) }
            .map { Option(id: $0.identifier, name: $0.name, quality: $0.quality, isPersonal: $0.voiceTraits.contains(.isPersonalVoice)) }
            .sorted { ($0.isPersonal ? 1 : 0, $0.quality.rawValue, $1.name) > ($1.isPersonal ? 1 : 0, $1.quality.rawValue, $0.name) }
    }

    /// The picked voice when it speaks the text's language, otherwise the best installed voice for that language, preferring the device's own region.
    /// The language is read from the text only when it is clear, since a short line cannot be judged; otherwise it is the device's.
    static func voice(for text: String) -> AVSpeechSynthesisVoice? {
        let language = detectedLanguage(of: text) ?? deviceLanguage
        if let id = VoicePreferences.voiceIdentifier, let picked = AVSpeechSynthesisVoice(identifier: id), picked.language.hasPrefix(language) { return picked }
        let region = language == deviceLanguage ? Locale.current.identifier(.bcp47) : nil
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(language) && !$0.voiceTraits.contains(.isPersonalVoice) }
            .max { ($0.quality.rawValue, $0.language == region ? 1 : 0) < ($1.quality.rawValue, $1.language == region ? 1 : 0) }
            ?? AVSpeechSynthesisVoice(language: language)
    }

    private static func detectedLanguage(of text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(text.prefix(300)))
        guard let lead = recognizer.dominantLanguage, recognizer.languageHypotheses(withMaximum: 1)[lead, default: 0] >= 0.8 else { return nil }
        return lead.rawValue.split(separator: "-").first.map(String.init)
    }
}

/// Speaks with the system's speech synthesizer, in the person's picked voice and rate. Lines queue and play back to back; `stop` cuts what is playing and what is waiting.
/// It uses the app's audio session and never changes it: a voice conversation or a read-aloud owns that (`VoiceAudio`).
@MainActor @Observable
final class SpeechSynth: NSObject, SpeechOutput {
    private(set) var isSpeaking = false
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var live: [ObjectIdentifier: AVSpeechUtterance] = [:]
    @ObservationIgnored private var waiters: [CheckedContinuation<Bool, Never>] = []
    @ObservationIgnored private var cutShort = false
    @ObservationIgnored private var pulse: (at: ContinuousClock.Instant, height: Float) = (ContinuousClock.now - .seconds(10), 0)
    @ObservationIgnored private var tail = ""

    /// Words are all the synthesizer reports, so the level is a pulse at each word that fades before the next. Read every frame by the orb, not observed.
    var level: Float {
        guard isSpeaking else { return 0 }
        return max(0, 1 - Float((ContinuousClock.now - pulse.at) / .milliseconds(260))) * pulse.height
    }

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
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.contains(where: { $0.isLetter || $0.isNumber }) else { return }
        let utterance = AVSpeechUtterance(string: line)
        utterance.voice = VoiceCatalog.voice(for: line)
        utterance.rate = VoicePreferences.rate
        live[ObjectIdentifier(utterance)] = utterance
        tail = String((tail + " " + line).suffix(600))
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func drained() async -> Bool {
        guard isSpeaking else { return true }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func stop() {
        guard isSpeaking else { return }
        live.removeAll()
        synthesizer.stopSpeaking(at: .immediate)
        finishRun(completed: false)
    }

    /// True when `heard` is a stretch of what was just said, so a microphone that picked Rick up is not taken for the person. O(length of the tail).
    func isEcho(_ heard: String) -> Bool {
        let words = Self.fold(heard)
        return words.count >= 8 && Self.fold(tail).contains(words)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
    }

    private func wordSpoken(length: Int) {
        pulse = (ContinuousClock.now, min(1, 0.45 + Float(length) / 12))
    }

    private func ended(_ id: ObjectIdentifier, completed: Bool) {
        guard live.removeValue(forKey: id) != nil else { return }
        cutShort = cutShort || !completed
        if live.isEmpty { finishRun(completed: !cutShort) }
    }

    private func finishRun(completed: Bool) {
        isSpeaking = false
        cutShort = false
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume(returning: completed) }
    }
}

extension SpeechSynth: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange, utterance: AVSpeechUtterance) {
        let length = characterRange.length
        Task { @MainActor in wordSpoken(length: length) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in ended(id, completed: true) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in ended(id, completed: false) }
    }
}
