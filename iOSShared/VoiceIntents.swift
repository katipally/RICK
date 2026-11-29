import AppIntents

/// Mute or unmute Rick's microphone from the Live Activity. It sets the state it names instead of flipping it, so a button pressed twice does not undo itself. Run in the app's own process, where the conversation is.
struct MuteVoiceIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Mute Rick's microphone"
    static let isDiscoverable = false

    @Parameter(title: "Muted") var muted: Bool

    init() {}

    init(muted: Bool) { self.muted = muted }

    func perform() async throws -> some IntentResult {
        #if !RICK_WIDGET
        let muted = muted
        await TaskActivityCenter.pressing(.mute) { await VoiceSession.live?.setMuted(muted) }
        #endif
        return .result()
    }
}

/// Ends the voice conversation from the Live Activity: the microphone closes and the activity goes away.
struct EndVoiceIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "End voice with Rick"
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        #if !RICK_WIDGET
        await TaskActivityCenter.pressing(.end) { await VoiceSession.live?.endAndWait() }
        #endif
        return .result()
    }
}

/// Starts a voice conversation with Rick that keeps going with the screen off, from the Action Button, Siri, Control Center or a Home Screen widget. As an audio recording intent it may open the microphone with the app in the background,
/// on the condition that a Live Activity shows it for as long as it records, so `perform` starts that too. Rick comes to the front only when the microphone has not been allowed yet, since that question needs a screen.
struct StartVoiceIntent: LiveActivityIntent, AudioRecordingIntent {
    static let title: LocalizedStringResource = "Talk to Rick"
    static let description = IntentDescription("Starts a voice conversation with Rick that keeps listening with the screen off. A Live Activity shows it, with buttons to mute and end it.")
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    init() {}

    func perform() async throws -> some IntentResult {
        #if !RICK_WIDGET
        var showing = false
        if await !VoiceSession.canListen, systemContext.currentMode.canContinueInForeground {
            try await continueInForeground(alwaysConfirm: false)
            showing = true
        }
        await VoiceSession.startFromIntent(showing: showing)
        #endif
        return .result()
    }
}
