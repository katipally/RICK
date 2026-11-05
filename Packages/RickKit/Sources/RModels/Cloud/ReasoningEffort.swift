import Foundation

/// How hard a model thinks, as Settings stores it per provider. `default` is the quickest setting the model takes, which `ModelRouter.effort` works out: off where the model can be switched off, else `low`, else nothing is sent.
public enum Effort: String, CaseIterable, Sendable {
    case `default`, off, low, medium, high

    /// The levels worth offering for `model` under `provider` (a `CloudProvider` raw value), or empty when nothing applies.
    /// `default` leads whenever there is a choice.
    public static func levels(provider: String, modelID model: String) -> [Effort] {
        CloudProvider(rawValue: provider).map { ModelCatalog.traits($0, model).efforts } ?? []
    }

    /// What `default` stands for among `levels`: off where the model can be switched off, else `low`, else `default` itself, which sends nothing.
    public static func quickest(of levels: [Effort]) -> Effort { levels.contains(.off) ? .off : levels.contains(.low) ? .low : .default }

    /// `output_config.effort` on Anthropic's Messages API; off is a `thinking` value instead.
    var anthropicEffort: String? { [.low, .medium, .high].contains(self) ? rawValue : nil }

    /// `reasoning_effort` on Chat Completions. The first GPT-5 models stop at `minimal`; later ones have `none`.
    func chatValue(model: String) -> String? {
        switch self {
        case .default: nil
        case .off: ModelCatalog.traits(.openai, model).offValue
        default: rawValue
        }
    }

    /// `generationConfig.thinkingConfig`. Gemini 2.5 takes a token budget, later models a level.
    func geminiThinking(model: String) -> [String: Any]? {
        switch self {
        case .default: return nil
        case _ where ModelCatalog.traits(.google, model).thinkingBudget:
            return ["thinkingBudget": self == .off ? 0 : self == .low ? 1_024 : self == .medium ? 8_192 : 24_576]
        case .off: return ["thinkingLevel": "minimal"]
        default: return ["thinkingLevel": rawValue]
        }
    }
}
