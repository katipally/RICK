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

    /// Counted before the activation finishes, so an `endConversation` that lands meanwhile balances it.
    static func beginConversation() async throws {
        conversations += 1
        try await reactivate()
    }

    /// Takes the session back after an interruption or a media services reset, without counting another conversation.
    static func reactivate() async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker])
        _ = try await session.activate(options: [])
    }

    static func beginPlayback() async throws {
        playbacks += 1
        guard conversations == 0 else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        _ = try await session.activate(options: [])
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
        Task { _ = try? await AVAudioSession.sharedInstance().deactivate(options: .notifyOthersOnDeactivation) }
    }

    /// Interruptions (a call, Siri, an alarm), the loss of the output device and a media services reset, until the stream is dropped.
    /// The values are read inside the notification's closure, which is not isolated, so nothing non-Sendable crosses.
    static func events() -> AsyncStream<Event> {
        AsyncStream { continuation in
            let center = NotificationCenter.default
            nonisolated(unsafe) let observers: [any NSObjectProtocol] = [
                center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: nil) { note in
                    let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                    if context?.source == .system { continuation.yield(.interrupted) }
                },
                center.addObserver(forName: AVAudioSession.resumptionRecommendationNotification, object: nil, queue: nil) { note in
                    let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                    continuation.yield(.interruptionEnded(shouldResume: context?.recommendation == .shouldResume))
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
