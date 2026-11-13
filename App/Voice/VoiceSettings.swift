import RHome

/// What the hands-free controller reads from settings, read fresh each time so a change applies at once.
struct HandsFreeSettings: Equatable {
    var enabled = false
    var trigger = "tap"
    var endpoint = Duration.milliseconds(850)
    var conversationWindow = Duration.seconds(8)
    var bargeIn = false
}

extension RickCore {
    var handsFree: HandsFreeSettings {
        let settings = settingsFile.value
        return HandsFreeSettings(enabled: settings.handsFreeEnabled, trigger: settings.handsFreeTrigger, endpoint: .milliseconds(settings.endpointMs),
                                 conversationWindow: .seconds(settings.conversationWindowSeconds), bargeIn: settings.bargeInEnabled)
    }
    var spokenProgress: Bool { settingsFile.value.spokenProgress }
    var speakTaskResults: Bool { settingsFile.value.speakTaskResults }
    var cursorCompanion: Bool { settingsFile.value.cursorCompanion }
    var speakProactive: Bool { settingsFile.value.speakProactive }

    func setVoiceOption(_ change: (inout RickSettings) -> Void) throws { try settingsFile.update(change) }
}
