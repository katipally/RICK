import RHome

/// What the hands-free controller reads from settings, read fresh each time so a change applies at once.
struct HandsFreeSettings: Equatable {
    var enabled = false
    var trigger = "tap"
    var endpoint = Duration.milliseconds(850)
    var conversationMode = false
    var conversationWindow = Duration.seconds(6)
}

extension RickCore {
    var handsFree: HandsFreeSettings {
        let settings = settingsFile.value
        return HandsFreeSettings(enabled: settings.handsFreeEnabled, trigger: settings.handsFreeTrigger, endpoint: .milliseconds(settings.endpointMs),
                                 conversationMode: settings.conversationMode, conversationWindow: .seconds(settings.conversationWindowSeconds))
    }
    var spokenProgress: Bool { settingsFile.value.spokenProgress }
    var speakTaskResults: Bool { settingsFile.value.speakTaskResults }

    func setVoiceOption(_ change: (inout RickSettings) -> Void) throws { try settingsFile.update(change) }
}
