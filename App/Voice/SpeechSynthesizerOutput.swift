import AVFoundation
import NaturalLanguage
import Observation
import RChat
import RHome

/// Chooses the language a line is spoken in: the one it is written in when that is clear, else the person's first language.
struct VoicePicker {
    /// How sure the recognizer must be of a line's language before the line is spoken in it.
    static let confident = 0.6
    /// Only this much of a line is read to tell its language, which bounds the cost of a very long one.
    private static let sample = 400

    var preferred = Locale.preferredLanguages
    /// The language of the voice the person chose in System Settings, which speaks any line that has none of its own.
    var chosen = AVSpeechSynthesisVoice(language: nil)?.language
    var recognize: (String) -> (language: String, confidence: Double)? = VoicePicker.recognize

    /// The language `text` is written in when the recognizer is sure, else the person's first language. O(min(n, 400)).
    func target(for text: String) -> String? {
        recognize(String(text.prefix(Self.sample))).flatMap { $0.confidence >= Self.confident ? $0.language : nil } ?? preferred.first
    }

    /// The language tag to speak `text` in, or nil when the person's own voice already speaks it.
    func language(for text: String) -> String? {
        guard let wanted = target(for: text) else { return nil }
        let code = Self.code(wanted)
        return code == chosen.map(Self.code) ? nil : preferred.first { Self.code($0) == code } ?? wanted
    }

    static func code(_ tag: String) -> String { Locale.Language(identifier: tag).languageCode?.identifier ?? tag }

    private static func recognize(_ text: String) -> (language: String, confidence: Double)? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.languageHypotheses(withMaximum: 1).first.map { ($0.key.rawValue, $0.value) }
    }
}

/// The system synthesizer speaking straight to the default output, with no shared engine. It is the last resort when the engine cannot start.
@MainActor
protocol DirectSpeaker: AnyObject {
    /// Runs as each word is about to be said, with the range of the word in the utterance's text.
    var onWord: ((AVSpeechUtterance, NSRange) -> Void)? { get set }
    var onFinish: ((AVSpeechUtterance) -> Void)? { get set }
    func speak(_ utterance: AVSpeechUtterance)
    func stop()
}

@MainActor
final class SystemDirectSpeaker: NSObject, DirectSpeaker, AVSpeechSynthesizerDelegate {
    var onWord: ((AVSpeechUtterance, NSRange) -> Void)?
    var onFinish: ((AVSpeechUtterance) -> Void)?
    private lazy var synthesizer: AVSpeechSynthesizer = {
        let made = AVSpeechSynthesizer()
        made.delegate = self
        return made
    }()

    func speak(_ utterance: AVSpeechUtterance) { synthesizer.speak(utterance) }
    func stop() { synthesizer.stopSpeaking(at: .immediate) }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange, utterance: AVSpeechUtterance) {
        nonisolated(unsafe) let utterance = utterance
        Task { @MainActor in onWord?(utterance, range) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        nonisolated(unsafe) let utterance = utterance
        Task { @MainActor in onFinish?(utterance) }
    }
}

/// Speaks with the system voices, which run on this Mac: no network, no permission prompt.
/// The synthesizer renders each line to audio far faster than it plays, and the shared engine plays it, so the speakers' output is known to echo cancellation and `level` is its loudness.
/// Lines are rendered one after another, since the synthesizer does not keep several in order when asked to write them at once. It marks every word with where it falls in the audio,
/// and those marks are played out on the clock of the audio, so `heard(words:at:)` and the pace follow what is heard, not what was rendered.
/// Each line is spoken in the language it is written in. If the shared engine cannot start, the lines go to `DirectSpeaker` instead: they are still heard, but without echo cancellation, so there is no barge-in.
@MainActor @Observable
final class SpeechSynthesizerOutput: SpeechOutput {
    /// Audio is handed to the engine in pieces of about this many samples, not in the synthesizer's 256-frame buffers.
    private static let batch = Int(VoiceAudioEngine.playbackRate / 10)
    /// Speech that goes straight to the speakers cannot be measured, so the level only shows that it is speaking.
    private static let directLevel: Float = 0.5

    var isSpeaking: Bool { !lines.isEmpty }
    var level: Float { isSpeaking ? (direct ? Self.directLevel : audio.level) : 0 }
    var levelIsLoudness: Bool { !direct }
    var wordsPerSecond: Double { pace.wordsPerSecond }
    var wordsSpoken: (queued: Int, heard: Double)? { direct ? nil : (queuedWords, heardWords) }

    private enum Event: @unchecked Sendable {
        case audio(AVAudioPCMBuffer)
        case marks([AVSpeechSynthesisMarker])
        case end
    }

    private final class Line {
        var utterance: AVSpeechUtterance
        var task: Task<Void, Never>?
        var rendering = false
        var rendered = false
        var cancelled = false
        var converter: AVAudioConverter?
        var bytesPerSecond: Double?
        var batch: [Float] = []
        var scheduled = 0
        var played = 0
        /// Frames of the buffers that have been heard, at the engine's rate.
        var playedFrames = 0
        var seconds = 0.0
        /// When the first sample of the line is expected to be heard.
        var begin: ContinuousClock.Instant?
        /// Words the synthesizer marked, as bytes into the line's source audio. The first `clocked` are on the clock.
        var words: [(bytes: Int, range: NSRange)] = []
        var clocked = 0
        let wordCount: Int

        init(_ utterance: AVSpeechUtterance) { self.utterance = utterance; wordCount = WordPacer.wordCount(utterance.speechString) }
    }

    private let audio: VoiceAudioEngine
    private let makeSynthesizer: () -> AVSpeechSynthesizer
    /// Made when a line is first rendered, and dropped when a render is cut off, so a late callback from the old one cannot reach what follows.
    @ObservationIgnored private var synthesizer: AVSpeechSynthesizer?
    private let directSpeaker: any DirectSpeaker
    private var lines: [Line] = []
    /// True while the lines go to `directSpeaker` because the engine could not start.
    private var direct = false
    @ObservationIgnored private var lease: AudioLease?
    @ObservationIgnored private var waiters: [CheckedContinuation<Bool, Never>] = []
    @ObservationIgnored private var unspeakable = false
    @ObservationIgnored private var pace = SpeechPace()
    @ObservationIgnored private var lastWord: (at: ContinuousClock.Instant, words: Int)?
    /// Words queued since this output was made, and how many were heard: each word counts when its sound begins, and a line that was cut off counts whole.
    @ObservationIgnored private var queuedWords = 0
    @ObservationIgnored private var heardWords = 0.0
    /// When the line that started this stretch of speech was queued, until its first word is heard.
    @ObservationIgnored private var queuedAt: ContinuousClock.Instant?
    /// The turn that line belonged to, for the log line its first word ends.
    @ObservationIgnored private var queuedTag: TurnTag?
    @ObservationIgnored private var stretch = 0
    @ObservationIgnored private var picker = VoicePicker()
    @ObservationIgnored private var voices: [String: AVSpeechSynthesisVoice?] = [:]
    /// When the audio scheduled so far ends.
    @ObservationIgnored private var playhead = ContinuousClock.now
    @ObservationIgnored private var cues: [(at: ContinuousClock.Instant, words: Int)] = []
    @ObservationIgnored private var cueTask: Task<Void, Never>?

    init(audio: VoiceAudioEngine, direct: any DirectSpeaker = SystemDirectSpeaker(), makeSynthesizer: @escaping () -> AVSpeechSynthesizer = { AVSpeechSynthesizer() }) {
        self.audio = audio
        self.makeSynthesizer = makeSynthesizer
        directSpeaker = direct
        direct.onWord = { [weak self] utterance, range in self?.said(range, of: utterance) }
        direct.onFinish = { [weak self] utterance in self?.finishDirect(utterance) }
    }

    func speak(_ text: String) async -> Bool {
        stop()
        enqueue(text)
        return await drained()
    }

    func enqueue(_ text: String) {
        guard !AVSpeechSynthesisVoice.speechVoices().isEmpty else { unspeakable = true; return }
        if lines.isEmpty {
            queuedAt = .now
            queuedTag = TurnTag.current
            picker = VoicePicker()
            lease = audio.acquireSpeaking()
            stretch += 1
            Task { [weak self, stretch] in
                await self?.audio.settled()
                if let self, stretch == self.stretch, engineFailed { fallBack() }
            }
        }
        let line = Line(utterance(for: text))
        queuedWords += line.wordCount
        lines.append(line)
        if direct { speakDirectly(line) } else { renderNext() }
    }

    /// Makes the engine warm for speech that is about to be queued.
    func prewarm() { audio.prewarm() }

    func drained() async -> Bool {
        if unspeakable { unspeakable = false; return false }
        guard !lines.isEmpty else { return true }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func duck(_ on: Bool) { audio.duck(on) }

    func stop() {
        cancelRender()
        if !lines.isEmpty { audio.cancelPlayback() }
        if direct { directSpeaker.stop() }
        direct = false
        lines = []
        heardWords = Double(queuedWords)
        cues = []
        cueTask?.cancel()
        cueTask = nil
        lease?.release()
        lease = nil
        playhead = .now
        unspeakable = false
        lastWord = nil
        queuedAt = nil
        queuedTag = nil
        settle(false)
    }

    private func settle(_ finished: Bool) {
        let done = waiters
        waiters = []
        for waiter in done { waiter.resume(returning: finished) }
    }

    /// Cuts off every line and stops the synthesizer from rendering one that is still being written. Its next line gets a fresh synthesizer.
    private func cancelRender() {
        let unfinished = lines.contains { $0.rendering && !$0.rendered }
        for line in lines { line.cancelled = true; line.task?.cancel() }
        guard unfinished else { return }
        synthesizer?.stopSpeaking(at: .immediate)
        synthesizer = nil
    }

    private func renderNext() {
        guard !lines.contains(where: { $0.rendering && !$0.rendered }), let next = lines.first(where: { !$0.rendering }) else { return }
        next.rendering = true
        let (events, out) = AsyncStream<Event>.makeStream()
        let synthesizer = synthesizer ?? makeSynthesizer()
        self.synthesizer = synthesizer
        synthesizer.write(next.utterance, toBufferCallback: { buffer in
            // A buffer with no frames is how the synthesizer says the line is done.
            if let buffer = buffer as? AVAudioPCMBuffer, buffer.frameLength > 0 { out.yield(.audio(buffer)) } else { out.yield(.end); out.finish() }
        }, toMarkerCallback: { out.yield(.marks($0)) })
        next.task = Task { [weak self] in
            for await event in events {
                guard let self, !next.cancelled else { return }
                handle(event, of: next)
            }
        }
    }

    private func handle(_ event: Event, of line: Line) {
        switch event {
        case .audio(let buffer):
            if line.converter == nil {
                line.converter = AVAudioConverter(from: buffer.format, to: VoiceAudioEngine.playbackFormat)
                line.bytesPerSecond = buffer.format.sampleRate * Double(buffer.format.streamDescription.pointee.mBytesPerFrame)
            }
            if let converter = line.converter { line.batch += Self.samples(of: buffer, using: converter) }
            if line.batch.count >= Self.batch { schedule(line) }
        case .marks(let marks):
            for mark in marks where mark.mark == .word { line.words.append((mark.byteSampleOffset, mark.textRange)) }
            putWordsOnTheClock(of: line)
        case .end:
            schedule(line)
            putWordsOnTheClock(of: line)
            line.rendered = true
            renderNext()
            finishIfDone(line)
        }
    }

    private func schedule(_ line: Line) {
        defer { line.batch.removeAll(keepingCapacity: true) }
        guard !line.batch.isEmpty, let buffer = audio.buffer(of: line.batch) else { return }
        let frames = line.batch.count
        let duration = Double(frames) / VoiceAudioEngine.playbackRate
        let start = max(.now, playhead)
        if line.begin == nil { line.begin = start }
        playhead = start + .seconds(duration)
        line.seconds += duration
        line.scheduled += 1
        audio.play(buffer) { [weak self, line] in
            guard let self else { return }
            // The engine hands back what it could not play when it fails to start.
            if engineFailed { return fallBack() }
            line.played += 1
            line.playedFrames += frames
            finishIfDone(line)
        }
        putWordsOnTheClock(of: line)
    }

    /// A word is put on the clock once the audio that holds it has been scheduled, at the moment that audio is expected to reach the speakers.
    private func putWordsOnTheClock(of line: Line) {
        guard let begin = line.begin, let bytesPerSecond = line.bytesPerSecond else { return }
        let text = line.utterance.speechString as NSString
        var taken = 0
        for word in line.words[line.clocked...] {
            let offset = Double(word.bytes) / bytesPerSecond
            guard offset <= line.seconds else { break }
            taken += 1
            if NSMaxRange(word.range) <= text.length {
                cues.append((begin + .seconds(offset), WordPacer.wordCount(text.substring(with: word.range))))
            }
        }
        line.clocked += taken
        guard taken > 0, cueTask == nil else { return }
        cueTask = Task { [weak self] in
            while let self, let cue = cues.first {
                try? await Task.sleep(until: cue.at, clock: .continuous)
                guard !Task.isCancelled else { return }
                cues.removeFirst()
                heard(words: cue.words, at: cue.at)
            }
            self?.cueTask = nil
        }
    }

    private func finishIfDone(_ line: Line) {
        guard line.rendered, line.played == line.scheduled, let index = lines.firstIndex(where: { $0 === line }) else { return }
        lines.remove(at: index)
        heardWords = max(heardWords, Double(queuedWords - lines.reduce(0) { $0 + $1.wordCount }))
        guard lines.isEmpty else { return }
        lease?.release()
        lease = nil
        lastWord = nil
        settle(audio.failure == nil)
    }

    /// A cue marks where the previous range ended, so the time since it is how long that range took to say.
    private func heard(words: Int, at: ContinuousClock.Instant) {
        if let queuedAt {
            RickLog.info("System voice: first audio \(Int((at - queuedAt) / .milliseconds(1))) ms after the first line was queued\(queuedTag?.suffix ?? "")")
            self.queuedAt = nil
        }
        if let last = lastWord { pace.observe(words: last.words, over: (at - last.at) / .seconds(1)) }
        lastWord = (at, words)
        heardWords += Double(words)
    }

    private var engineFailed: Bool { audio.failure != nil && !audio.isRunning }

    /// The shared engine cannot start, so what is queued is spoken straight to the default output, in order. Barge-in and echo cancellation are unavailable until it can start again.
    private func fallBack() {
        guard !direct, !lines.isEmpty else { return }
        direct = true
        RickLog.info("System voice: the shared audio engine could not start (\(audio.failure?.localizedDescription ?? "unknown")), speaking straight to the default output without barge-in")
        cancelRender()
        audio.cancelPlayback()
        cues = []
        cueTask?.cancel()
        cueTask = nil
        lease?.release()
        lease = nil
        for line in lines { speakDirectly(line, from: resumePoint(of: line)) }
    }

    /// Where in its text a line goes on once the engine is gone: the first word whose start has not been heard, or the last word when all had started.
    /// The start of the text when nothing was heard or no word was marked. O(words).
    private func resumePoint(of line: Line) -> Int {
        guard line.playedFrames > 0, let bytesPerSecond = line.bytesPerSecond else { return 0 }
        let heard = Double(line.playedFrames) / VoiceAudioEngine.playbackRate
        let word = line.words.first { Double($0.bytes) / bytesPerSecond >= heard } ?? line.words.last
        return word.map { min($0.range.location, (line.utterance.speechString as NSString).length) } ?? 0
    }

    /// A fresh utterance, since one that was rendered cannot be queued again.
    private func speakDirectly(_ line: Line, from start: Int = 0) {
        let fresh = AVSpeechUtterance(string: (line.utterance.speechString as NSString).substring(from: start))
        fresh.voice = line.utterance.voice
        line.utterance = fresh
        directSpeaker.speak(fresh)
    }

    private func said(_ range: NSRange, of utterance: AVSpeechUtterance) {
        let text = utterance.speechString as NSString
        guard NSMaxRange(range) <= text.length else { return }
        heard(words: WordPacer.wordCount(text.substring(with: range)), at: .now)
    }

    private func finishDirect(_ utterance: AVSpeechUtterance) {
        guard direct, let index = lines.firstIndex(where: { $0.utterance === utterance }) else { return }
        lines.remove(at: index)
        guard lines.isEmpty else { return }
        direct = false
        lastWord = nil
        settle(true)
    }

    private func utterance(for text: String) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        if let tag = picker.language(for: text) { utterance.voice = voice(speaking: tag) }
        return utterance
    }

    /// The voice for a language tag, looked up once. Nil leaves the choice to the system.
    private func voice(speaking tag: String) -> AVSpeechSynthesisVoice? {
        if let known = voices[tag] { return known }
        let found = AVSpeechSynthesisVoice(language: tag) ?? AVSpeechSynthesisVoice.speechVoices().first { VoicePicker.code($0.language) == VoicePicker.code(tag) }
        voices[tag] = .some(found)
        return found
    }

    /// `buffer` at the engine's rate. The converter is the line's own, so its state carries from one buffer to the next.
    private static func samples(of buffer: AVAudioPCMBuffer, using converter: AVAudioConverter) -> [Float] {
        let ratio = VoiceAudioEngine.playbackRate / buffer.format.sampleRate
        guard let converted = AVAudioPCMBuffer(pcmFormat: VoiceAudioEngine.playbackFormat, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64) else { return [] }
        var supplied = false
        var failure: NSError?
        converter.convert(to: converted, error: &failure) { _, status in
            guard !supplied else { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard failure == nil, let channel = converted.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
    }
}
