import RChat
import RModels

extension RickCore {
    /// The choice a role's helper runs on, when the person picked one for it. Nil follows the `fast` slot.
    func ownCrewChoice(for role: String) -> HelperChoice? { settingsFile.value.crewModels[role].map { HelperChoice(setting: $0) } }
    func setCrewChoice(_ choice: HelperChoice?, for role: String) throws { try settingsFile.update { $0.crewModels[role] = choice?.setting } }

    /// Where a crew helper's own turn runs. Nil, from the choice `same`, follows the chat's route.
    func crewModel(for role: String) -> ModelArgument? { ModelArgument((ownCrewChoice(for: role) ?? auxChoice(.fast)).setting) }

    var fanOutLimit: Int { settingsFile.value.fanOutLimit }
    func setFanOutLimit(_ limit: Int) throws { try settingsFile.update { $0.fanOutLimit = limit } }

    var longJobMinutes: Int { settingsFile.value.longJobMinutes }
    func setLongJobMinutes(_ minutes: Int) throws { try settingsFile.update { $0.longJobMinutes = minutes } }

    /// What judges a helper's report and combines a crew's: the `fast` slot, else the chat's route when it leaves this Mac, else the model on this Mac.
    func crewBackend() async -> LocalBackend? {
        let local = deferredModel()
        let remote = subAgents(local: local.backend, localSeesImages: local.seesImages, choice: nil) { ModelRouter.Need(tokens: 4_000, images: false) }.remote
        if let backend = await remote() { return backend }
        return await local.backend()
    }
}
