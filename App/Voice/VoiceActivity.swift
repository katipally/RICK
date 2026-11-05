/// Turns frames that are or are not loud enough into the moment voice begins and the moment it ends. Voice begins once it has lasted `onset`, and ends once it has been gone for `quiet`.
/// Each frame brings its own time in seconds, so this never reads a clock and costs O(1) per frame.
struct VoiceActivity: Equatable {
    enum Event: Equatable { case began, ended }

    let onset: Double
    let quiet: Double
    /// A dip this short inside the onset does not restart it, since speech dips between syllables.
    let bridge: Double
    private(set) var speaking = false
    private var runStart: Double?
    private var lastActive: Double?

    init(onset: Double, quiet: Double, bridge: Double = 0.1) {
        self.onset = onset; self.quiet = quiet; self.bridge = bridge
    }

    mutating func feed(active: Bool, at now: Double) -> Event? {
        if speaking {
            if active { lastActive = now; return nil }
            guard now - (lastActive ?? now) >= quiet else { return nil }
            reset()
            return .ended
        }
        guard active else {
            if let last = lastActive, now - last > bridge { (runStart, lastActive) = (nil, nil) }
            return nil
        }
        lastActive = now
        let start = runStart ?? now
        runStart = start
        guard now - start >= onset else { return nil }
        speaking = true
        runStart = nil
        return .began
    }

    mutating func reset() { (speaking, runStart, lastActive) = (false, nil, nil) }
}

/// Decides whether the microphone hears more than Rick's own voice coming back through the speakers.
/// The speakers' level is known, so it learns how many dB below that level the microphone sits (`coupling`) from the first frames of each reply,
/// and calls a frame active only when the microphone is `margin` dB above what that coupling predicts. With echo cancellation on, what is left of the echo is far below the speaker level, so the margin can be smaller. Without playback there is no echo to predict, so the caller's own voice test decides.
/// A speaker level that is not a loudness (`measured` false) predicts nothing, so a fixed, higher floor stands in for the prediction.
struct EchoGate {
    /// A speaker level below this plays nothing worth predicting.
    static let audible: Float = 0.1
    static let basicMargin: Float = 10
    static let cancelledMargin: Float = 6
    /// The microphone's own noise floor, in dB below full scale for the loudest band. Nothing quieter is the person.
    static let minimum: Float = -45
    /// When the speaker level is only a word pulse, nothing can be predicted from it, so the microphone must be this loud, which the echo of a moderate volume does not reach.
    static let pulseFloor: Float = -30
    private static let learnFrames = 10
    private static let rate: Float = 0.05
    /// The speaker meter reads this many dB below full scale as level 0 and spans this many dB up to level 1, as the playback meter does.
    private static let meterFloor: Float = -50
    private static let meterRange: Float = 40

    var margin = EchoGate.basicMargin
    private var coupling: Float = 0
    private var learned = 0
    private var gap: Float = 0

    /// What live tuning needs to see: how far the microphone sat above the learned echo, against the margin it has to clear.
    var readout: String { "echo coupling \(Int(coupling.rounded())) dB, last gap \(Int(gap.rounded())) dB, margin \(Int(margin.rounded())) dB" }

    /// `loudness` is the loudest band of the microphone in dB, `speakerLevel` the output's 0...1 level, and `voiceLike` the verdict of an adaptive voice test that does not depend on the speakers.
    mutating func isActive(loudness: Float, speakerLevel: Float, measured: Bool = true, voiceLike: Bool) -> Bool {
        guard measured else { return voiceLike && loudness > Self.pulseFloor }
        guard speakerLevel > Self.audible else { return voiceLike && loudness > Self.minimum }
        gap = loudness - (Self.meterFloor + speakerLevel * Self.meterRange)
        if learned < Self.learnFrames {
            learned += 1
            coupling += (gap - coupling) / Float(learned)
            return false
        }
        if gap > coupling + margin, loudness > Self.minimum { return true }
        coupling += (gap - coupling) * Self.rate
        return false
    }

    mutating func reset() { (coupling, learned, gap) = (0, 0, 0) }
}
