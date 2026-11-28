import AVFoundation

/// The app's one audio session while it talks or listens. A conversation records and plays together; reading aloud only plays.
/// Counted, so a read-aloud that ends never takes the session from a voice conversation that began after it.
@MainActor
enum VoiceAudio {
    /// What the session reports that a conversation has to react to.
    enum Event: Sendable, Equatable {
        case interrupted
        case interruptionEnded(shouldResume: Bool)
        /// The headphones or the Bluetooth device that was in use went away.
        case outputLost
        case servicesReset
    }

    private static var conversations = 0
    private static var playbacks = 0

    static func beginConversation() throws {
        try reactivate()
        conversations += 1
    }

    /// Takes the session back after an interruption or a media services reset, without counting another conversation.
    static func reactivate() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker])
        try session.setActive(true)
    }

    static func beginPlayback() throws {
        if conversations == 0 {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
        }
        playbacks += 1
    }

    static func endConversation() {
        conversations = max(0, conversations - 1)
        release()
    }

    static func endPlayback() {
        playbacks = max(0, playbacks - 1)
        release()
    }

    private static func release() {
        guard conversations == 0, playbacks == 0 else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Interruptions (a call, Siri, an alarm), the loss of the output device and a media services reset, until the stream is dropped.
    /// The values are read inside the notification's closure, which is not isolated, so nothing non-Sendable crosses.
    static func events() -> AsyncStream<Event> {
        AsyncStream { continuation in
            let center = NotificationCenter.default
            nonisolated(unsafe) let observers: [any NSObjectProtocol] = [
                center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { note in
                    let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                    switch raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) {
                    case .began: continuation.yield(.interrupted)
                    case .ended:
                        let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
                        continuation.yield(.interruptionEnded(shouldResume: options.contains(.shouldResume)))
                    default: break
                    }
                },
                center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { note in
                    let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                    switch raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)) {
                    case .oldDeviceUnavailable: continuation.yield(.outputLost)
                    default: break
                    }
                },
                center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { _ in continuation.yield(.servicesReset) },
            ]
            continuation.onTermination = { _ in observers.forEach(center.removeObserver) }
        }
    }
}
