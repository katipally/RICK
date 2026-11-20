import RChat

extension RickCore {
    var fanOutLimit: Int { settingsFile.value.fanOutLimit }
    func setFanOutLimit(_ limit: Int) throws { try settingsFile.update { $0.fanOutLimit = limit } }

    var longJobMinutes: Int { settingsFile.value.longJobMinutes }
    func setLongJobMinutes(_ minutes: Int) throws { try settingsFile.update { $0.longJobMinutes = minutes } }

    /// What judges a helper's report and combines a crew's: the selected model, or nil when none is selected.
    func crewBackend() async -> LocalBackend? { await sideBackend() }
}
