import RHome

extension RickCore {
    var spokenProgress: Bool { settingsFile.value.spokenProgress }
    var speakTaskResults: Bool { settingsFile.value.speakTaskResults }
    var speakProactive: Bool { settingsFile.value.speakProactive }
    var voiceDictionary: [String] { settingsFile.value.voiceDictionary }

    func setVoiceOption(_ change: (inout RickSettings) -> Void) throws { try settingsFile.update(change) }
}
