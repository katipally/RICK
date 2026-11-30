import AppKit

/// A soft system sound, with a trackpad tap where one helps: system sounds so the app ships no audio.
enum SoundCue {
    case listenStart, listenStop, taskDone, needsApproval

    private var sound: NSSound.Name {
        switch self {
        case .listenStart: "Tink"
        case .listenStop: "Pop"
        case .taskDone: "Glass"
        case .needsApproval: "Ping"
        }
    }

    private var haptic: NSHapticFeedbackManager.FeedbackPattern? {
        switch self {
        case .listenStop: .levelChange
        case .needsApproval: .alignment
        case .listenStart, .taskDone: nil
        }
    }

    /// A sound still playing from the last cue is restarted, since a shared `NSSound` ignores `play()` while it plays.
    @MainActor func play() {
        if let sound = NSSound(named: sound) {
            sound.stop()
            sound.volume = 0.5
            sound.play()
        }
        if let haptic { NSHapticFeedbackManager.defaultPerformer.perform(haptic, performanceTime: .now) }
    }
}

extension RickCore {
    /// Plays `cue` unless the person turned Sound effects off.
    func cue(_ cue: SoundCue) { if settingsFile.value.soundEffects { cue.play() } }
}
