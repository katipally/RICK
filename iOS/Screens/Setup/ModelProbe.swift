import RChat
import RCore
import RHome
import RModels

/// What the last test of the picked model found. A new pick or key starts untested.
enum ModelCheck: Equatable {
    case untested, testing, passed, failed(ModelFailure)
}

/// One short round on the picked model, to learn before the first message whether it answers, as the Mac's setup does.
/// It asks the router what a real turn would, so a missing key or a missing OK fails here with the same words.
enum ModelProbe {
    static func failure(of settings: RickSettings) async -> ModelFailure? {
        let consent = ConsentLedger()
        consent.replace(with: settings.cloudConsent)
        let router = ModelRouter(selection: settings.model.flatMap(SelectedModel.init(setting:)), consent: consent, baseURLs: settings.cloudBaseURLs)
        let model = await RoutedChatModel.make(router: router, local: DeferredBackend(contextSize: 0) { LocalBackend.apple }) { FoundationChatModel(backend: $0) }
        defer { Task { await model.finished() } }
        do { for try await _ in model.stream(ModelRequest(system: "Reply with OK.", messages: [.user("Hi")], maxTokens: 16)) {} }
        catch { return ModelFailure.reported(matching: error.localizedDescription) ?? ModelFailure(.unknown, error.localizedDescription, actions: [.retry]) }
        return nil
    }
}
