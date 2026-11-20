import RHome

extension RickCore {
    var spokenProgress: Bool { settingsFile.value.spokenProgress }
    var speakTaskResults: Bool { settingsFile.value.speakTaskResults }
    var cursorCompanion: Bool { settingsFile.value.cursorCompanion }
    var speakProactive: Bool { settingsFile.value.speakProactive }

    func setVoiceOption(_ change: (inout RickSettings) -> Void) throws { try settingsFile.update(change) }
}
