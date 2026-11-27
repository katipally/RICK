import Foundation

/// What Rick knows about cloud models, in one place: the built-in picks per provider and what a model can do.
/// Providers list far more ids than are written here, so a model is read from the first row of its provider that fits its id, and every provider
/// ends in a row that fits any id. Put a new family above the row it sits inside.
/// Sources, all read 2026-11-02: platform.claude.com effort and thinking (which models refuse `disabled`), platform.minimax.io Messages API,
/// developers.openai.com model pages and reasoning guide, openrouter.ai reasoning tokens, aistudio.google.com thinking.
enum ModelCatalog {
    /// The window assumed for a server the person runs, which is usually small (Ollama starts at 4k to 32k by memory, per docs.ollama.com); the compactor handles the rest.
    static let customContextTokens = 8_192

    /// Only a fallback for when the provider's own list cannot be read. Newest and most capable first.
    /// OpenAI's GPT-6 models take tool calls only on the Responses API, so the Chat Completions default is the GPT-5.6 line.
    static let builtIn: [CloudProvider: [String]] = [
        .anthropic: ["claude-fable-5-1", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"],
        .google: ["gemini-4-argon", "gemini-3.8-flash", "gemini-3.5-flash-lite"],
        .openai: ["gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna"],
        .minimax: ["MiniMax-M3", "MiniMax-M3.1-Flash", "MiniMax-M2.7"],
        .openrouter: ["anthropic/claude-sonnet-5.5", "openai/gpt-6.1-sol", "google/gemini-3.8-flash", "deepseek/deepseek-v4-pro"],
    ]

    struct Traits: Sendable {
        /// The thinking levels worth offering, with `default` first; empty when nothing applies.
        var efforts: [Effort]
        /// Whether the model reads images, or nil when only the provider's own listing can say.
        var images: Bool? = true
        /// Whether the model calls tools, or nil when only the provider's own listing can say.
        var tools: Bool? = true
        /// `reasoning_effort` that stands for `Effort.off` on Chat Completions. The first GPT-5 models stop at `minimal`; later ones have `none`.
        var offValue = "none"
        /// `reasoning_effort` that Chat Completions requires on a request carrying tools, which is sent whatever the person chose.
        var toolsEffort: String?
        /// Chat Completions serves the model only when no tools are sent.
        var responsesOnlyWithTools = false
        /// Thinking is a token budget instead of a level (Gemini 2.5).
        var thinkingBudget = false
        /// The model refuses thinking `disabled`; `between_tools` is its lowest setting.
        var cannotDisableThinking = false
        /// The provider's own web search takes this model, so `web search` may go through it instead of the person's search key.
        var webSearch = true
    }

    private struct Row: Sendable {
        let provider: CloudProvider
        let fits: @Sendable (String) -> Bool
        let traits: Traits
        init(_ provider: CloudProvider, _ fits: @escaping @Sendable (String) -> Bool, _ traits: Traits) {
            self.provider = provider; self.fits = fits; self.traits = traits
        }
        /// The row of a provider that fits any id.
        init(_ provider: CloudProvider, _ traits: Traits) { self.init(provider, { _ in true }, traits) }
    }

    /// Traits of `id` under `provider`; O(rows). The id is read in lower case.
    static func traits(_ provider: CloudProvider, _ id: String) -> Traits {
        let id = id.lowercased()
        return rows.first { $0.provider == provider && $0.fits(id) }?.traits ?? Traits(efforts: [], images: false, tools: nil)
    }

    /// OpenAI's reasoning line: `o1`, `o3-mini`, `o4`.
    static func isOSeries(_ id: String) -> Bool { id.contains(/^o\d/) }

    private static func starting(_ parts: String...) -> @Sendable (String) -> Bool { { id in parts.contains { id.hasPrefix($0) } } }
    private static func containing(_ parts: String...) -> @Sendable (String) -> Bool { { id in parts.contains { id.contains($0) } } }

    private static let all = Effort.allCases
    private static let onOnly: [Effort] = [.default, .low, .medium, .high]

    private static let rows: [Row] = [
        // Claude 4.5 and older take no adaptive thinking, which this app always asks for. Web search takes Claude 4.5 and later only (web-search-tool page, read 2026-11-26).
        Row(.anthropic, { id in id.contains("claude-3") || ["-4-0", "-4-1", "claude-opus-4-2", "claude-sonnet-4-2"].contains { id.contains($0) } || ["claude-opus-4", "claude-sonnet-4"].contains(id) }, Traits(efforts: [], webSearch: false)),
        Row(.anthropic, containing("claude-3", "-4-5", "-4-1", "claude-opus-4-2", "claude-sonnet-4-2", "claude-haiku-4"), Traits(efforts: [])),
        Row(.anthropic, containing("fable", "mythos", "opus-5-5"), Traits(efforts: onOnly)),
        Row(.anthropic, containing("sonnet-5-5"), Traits(efforts: all, cannotDisableThinking: true)),
        Row(.anthropic, Traits(efforts: all)),

        // M3 and M3.1-Flash read images; the M2 ones do not. Only M3 takes the `adaptive` or `disabled` thinking switch, and it thinks only when `adaptive` is sent: M3.1-Flash always thinks and answers `disabled` with 400, and the M2 ones always think.
        Row(.minimax, starting("minimax-m3.1"), Traits(efforts: [])),
        Row(.minimax, starting("minimax-m3"), Traits(efforts: [.default, .high])),
        Row(.minimax, Traits(efforts: [], images: false)),

        // Chat Completions takes tools on GPT-6 only with reasoning_effort none, which the request always sends. GPT-6.1 and Astra are Responses API only with tools.
        Row(.openai, starting("gpt-6.1", "gpt-6-astra"), Traits(efforts: [], toolsEffort: "none", responsesOnlyWithTools: true)),
        Row(.openai, starting("gpt-6"), Traits(efforts: [], toolsEffort: "none")),
        Row(.openai, starting("gpt-5."), Traits(efforts: all)),
        Row(.openai, starting("gpt-5"), Traits(efforts: all, offValue: "minimal")),
        Row(.openai, { ModelCatalog.isOSeries($0) }, Traits(efforts: onOnly)),
        Row(.openai, Traits(efforts: [])),

        // Only Gemini 3 and later take a picture in a function result, so the older ones count as text only: a screenshot a tool returns would be refused.
        Row(.google, { !$0.hasPrefix("gemini-") || $0.hasPrefix("gemini-1") || $0.hasPrefix("gemini-2.0") }, Traits(efforts: [], images: false)),
        Row(.google, starting("gemini-2.5-pro"), Traits(efforts: onOnly, images: false, thinkingBudget: true)),
        Row(.google, starting("gemini-2.5"), Traits(efforts: all, images: false, thinkingBudget: true)),
        // These list `minimal` as a level, which is as close to off as Gemini goes.
        Row(.google, starting("gemini-3.8-flash", "gemini-3.6-flash", "gemini-3.5-flash-lite", "gemini-3-flash"), Traits(efforts: all)),
        Row(.google, starting("gemini-3-pro"), Traits(efforts: [.default, .low, .high])),
        Row(.google, Traits(efforts: onOnly)),

        // Whether a model behind these reads images is for the provider's listing to say.
        Row(.openrouter, Traits(efforts: all, images: nil, tools: nil)),
        Row(.custom, Traits(efforts: all, images: nil, tools: nil)),
    ]
}
