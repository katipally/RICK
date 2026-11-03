import Foundation

/// How hard a model thinks, as Settings stores it per provider. `default` sends nothing, so a request is exactly what it was before the setting existed.
public enum Effort: String, CaseIterable, Sendable {
    case `default`, off, low, medium, high

    /// The levels worth offering for `model` under `provider` (a `CloudProvider` raw value), or empty when nothing applies.
    /// `default` leads whenever there is a choice. Sources, all read 2026-11-02: platform.claude.com effort and thinking (which models refuse `disabled`),
    /// platform.minimax.io Messages API, developers.openai.com reasoning guide, openrouter.ai reasoning tokens, aistudio.google.com thinking.
    public static func levels(provider: String, modelID model: String) -> [Effort] {
        let id = model.lowercased()
        let all = allCases, onOnly = [Effort.default, .low, .medium, .high]
        switch provider {
        case "anthropic":
            // Claude 4.5 and older take no adaptive thinking, which this app always asks for.
            if ["claude-3", "-4-5", "-4-1", "claude-opus-4-2", "claude-sonnet-4-2", "claude-haiku-4"].contains(where: id.contains) { return [] }
            return ["fable", "mythos", "opus-5-5"].contains(where: id.contains) ? onOnly : all
        case "minimax": return id.hasPrefix("minimax-m3") ? [.default, .off] : []
        case "openai":
            if id.hasPrefix("gpt-6") { return [] } // Chat Completions takes tools on GPT-6 only with reasoning_effort none, which the request always sends.
            if id.hasPrefix("gpt-5") { return all }
            return id.contains(/^o\d/) ? onOnly : []
        case "google":
            guard id.hasPrefix("gemini-"), !id.hasPrefix("gemini-1"), !id.hasPrefix("gemini-2.0") else { return [] }
            if id.hasPrefix("gemini-2.5-pro") { return onOnly }
            if id.hasPrefix("gemini-2.5") || minimalLevel.contains(where: id.hasPrefix) { return all }
            return id.hasPrefix("gemini-3-pro") ? [.default, .low, .high] : onOnly
        case "openrouter", "custom": return all
        default: return []
        }
    }

    /// Gemini models that list `minimal` as a level, which is as close to off as they go.
    private static let minimalLevel = ["gemini-3.6-flash", "gemini-3.5-flash-lite", "gemini-3-flash"]

    /// `output_config.effort` on Anthropic's Messages API; off is a `thinking` value instead.
    var anthropicEffort: String? { [.low, .medium, .high].contains(self) ? rawValue : nil }

    /// `reasoning_effort` on Chat Completions. The first GPT-5 models stop at `minimal`; later ones have `none`.
    func chatValue(model: String) -> String? {
        switch self {
        case .default: nil
        case .off: model.lowercased().hasPrefix("gpt-5") && !model.lowercased().hasPrefix("gpt-5.") ? "minimal" : "none"
        default: rawValue
        }
    }

    /// `generationConfig.thinkingConfig`. Gemini 2.5 takes a token budget, later models a level.
    func geminiThinking(model: String) -> [String: Any]? {
        let id = model.lowercased()
        switch self {
        case .default: return nil
        case _ where id.hasPrefix("gemini-2.5"):
            return ["thinkingBudget": self == .off ? 0 : self == .low ? 1_024 : self == .medium ? 8_192 : 24_576]
        case .off: return ["thinkingLevel": "minimal"]
        default: return ["thinkingLevel": rawValue]
        }
    }
}
