import Foundation

/// US dollars per million tokens.
public struct Price: Codable, Sendable, Equatable {
    public var input: Double
    public var cacheWrite: Double
    public var cacheRead: Double
    public var output: Double
    public init(input: Double, cacheWrite: Double, cacheRead: Double, output: Double) { self.input = input; self.cacheWrite = cacheWrite; self.cacheRead = cacheRead; self.output = output }
}

/// What model use costs, keyed `provider:model-id` by prefix; the longest matching key wins. An owner file of the same shape (`{"key": Price}`) wins over the table.
public enum PriceTable {
    public static let checked = "2026-12-04"

    // Checked 2026-12-04 from https://platform.claude.com/docs/en/about-claude/pricing (through the claude-api skill, cached 2026-11-03; 5-minute cache writes are 1.25x input),
    // https://developers.openai.com/api/docs/pricing, https://aistudio.google.com/docs/pricing and https://platform.minimax.io/docs/guides/pricing.
    // OpenAI, Google and MiniMax bill no cache write, so it is the input price. Short-prompt tiers. OpenRouter resells at each model's own price, so it is left to the owner file.
    static let table: [String: Price] = [
        // Answers name their provider `apple-local` or `apple-pcc`, and settings say `apple` or `pcc`, so these two prefixes cover Apple's models.
        "apple": Price(input: 0, cacheWrite: 0, cacheRead: 0, output: 0),
        "pcc": Price(input: 0, cacheWrite: 0, cacheRead: 0, output: 0),
        "anthropic:claude-fable-5-2": Price(input: 8, cacheWrite: 10, cacheRead: 0.20, output: 40),
        "anthropic:claude-fable-5-1": Price(input: 10, cacheWrite: 12.5, cacheRead: 0.25, output: 50),
        "anthropic:claude-fable-5": Price(input: 10, cacheWrite: 12.5, cacheRead: 1, output: 50),
        "anthropic:claude-opus-5-5": Price(input: 4, cacheWrite: 5, cacheRead: 0.20, output: 20),
        "anthropic:claude-opus-5": Price(input: 5, cacheWrite: 6.25, cacheRead: 0.50, output: 25),
        "anthropic:claude-opus-4-8": Price(input: 5, cacheWrite: 6.25, cacheRead: 0.50, output: 25),
        "anthropic:claude-opus-4-7": Price(input: 5, cacheWrite: 6.25, cacheRead: 0.50, output: 25),
        "anthropic:claude-opus-4-6": Price(input: 5, cacheWrite: 6.25, cacheRead: 0.50, output: 25),
        "anthropic:claude-sonnet-5-5": Price(input: 2, cacheWrite: 2.5, cacheRead: 0.10, output: 10),
        "anthropic:claude-sonnet-5": Price(input: 2, cacheWrite: 2.5, cacheRead: 0.20, output: 10),
        "anthropic:claude-sonnet-4-6": Price(input: 3, cacheWrite: 3.75, cacheRead: 0.30, output: 15),
        "anthropic:claude-haiku-5-5": Price(input: 0.10, cacheWrite: 0.125, cacheRead: 0.01, output: 0.50),
        "anthropic:claude-haiku-4-5": Price(input: 1, cacheWrite: 1.25, cacheRead: 0.10, output: 5),
        "openai:gpt-6.2-astra": Price(input: 8, cacheWrite: 8, cacheRead: 0.40, output: 40),
        "openai:gpt-6.2-sol": Price(input: 2, cacheWrite: 2, cacheRead: 0.10, output: 10),
        "openai:gpt-6.1-sol": Price(input: 2, cacheWrite: 2, cacheRead: 0.10, output: 10),
        "openai:gpt-6.1-terra": Price(input: 1, cacheWrite: 1, cacheRead: 0.05, output: 5),
        "openai:gpt-6-astra": Price(input: 10, cacheWrite: 10, cacheRead: 1, output: 50),
        "openai:gpt-6-sol": Price(input: 2, cacheWrite: 2, cacheRead: 0.20, output: 10),
        "openai:gpt-6-luna": Price(input: 0.10, cacheWrite: 0.10, cacheRead: 0.01, output: 0.50),
        "openai:gpt-5.6-sol": Price(input: 5, cacheWrite: 5, cacheRead: 0.50, output: 30),
        "openai:gpt-5.6-terra": Price(input: 2, cacheWrite: 2, cacheRead: 0.20, output: 12),
        "openai:gpt-5.6-luna": Price(input: 0.20, cacheWrite: 0.20, cacheRead: 0.02, output: 1.20),
        "openai:gpt-5.5": Price(input: 5, cacheWrite: 5, cacheRead: 0.50, output: 30),
        "openai:gpt-5.5-pro": Price(input: 30, cacheWrite: 30, cacheRead: 30, output: 180),
        "openai:gpt-5.4": Price(input: 2.50, cacheWrite: 2.50, cacheRead: 0.25, output: 15),
        "openai:gpt-5.4-pro": Price(input: 30, cacheWrite: 30, cacheRead: 30, output: 180),
        "openai:gpt-5.4-mini": Price(input: 0.75, cacheWrite: 0.75, cacheRead: 0.075, output: 4.50),
        "openai:gpt-5.4-nano": Price(input: 0.20, cacheWrite: 0.20, cacheRead: 0.02, output: 1.25),
        "openai:gpt-5.2": Price(input: 1.75, cacheWrite: 1.75, cacheRead: 0.175, output: 14),
        "openai:gpt-5.2-pro": Price(input: 21, cacheWrite: 21, cacheRead: 21, output: 168),
        "openai:gpt-5.1": Price(input: 1.25, cacheWrite: 1.25, cacheRead: 0.125, output: 10),
        "openai:gpt-5": Price(input: 1.25, cacheWrite: 1.25, cacheRead: 0.125, output: 10),
        "openai:gpt-5-mini": Price(input: 0.25, cacheWrite: 0.25, cacheRead: 0.025, output: 2),
        "openai:gpt-5-nano": Price(input: 0.05, cacheWrite: 0.05, cacheRead: 0.005, output: 0.40),
        "openai:gpt-5-pro": Price(input: 15, cacheWrite: 15, cacheRead: 15, output: 120),
        "openai:gpt-4.1": Price(input: 2, cacheWrite: 2, cacheRead: 0.50, output: 8),
        "openai:gpt-4.1-mini": Price(input: 0.40, cacheWrite: 0.40, cacheRead: 0.10, output: 1.60),
        "openai:gpt-4o": Price(input: 2.50, cacheWrite: 2.50, cacheRead: 1.25, output: 10),
        "openai:gpt-4o-mini": Price(input: 0.15, cacheWrite: 0.15, cacheRead: 0.075, output: 0.60),
        "openai:o3": Price(input: 2, cacheWrite: 2, cacheRead: 0.50, output: 8),
        "openai:o3-pro": Price(input: 20, cacheWrite: 20, cacheRead: 20, output: 80),
        "google:gemini-4-carbon": Price(input: 4, cacheWrite: 4, cacheRead: 0.20, output: 20),
        "google:gemini-4-argon": Price(input: 4, cacheWrite: 4, cacheRead: 0.20, output: 20),
        "google:gemini-4-neon": Price(input: 3, cacheWrite: 3, cacheRead: 0.15, output: 15),
        "google:gemini-4-hydrogen": Price(input: 1.50, cacheWrite: 1.50, cacheRead: 0.075, output: 7.50),
        "google:gemini-3.8-flash": Price(input: 0.75, cacheWrite: 0.75, cacheRead: 0.075, output: 3.75),
        "google:gemini-3.6-flash": Price(input: 0.75, cacheWrite: 0.75, cacheRead: 0.075, output: 3.75),
        "google:gemini-3.5-flash-lite": Price(input: 0.30, cacheWrite: 0.30, cacheRead: 0.03, output: 2.50),
        "google:gemini-3.1-pro": Price(input: 2, cacheWrite: 2, cacheRead: 0.20, output: 12),
        "google:gemini-3.1-flash-lite": Price(input: 0.25, cacheWrite: 0.25, cacheRead: 0.025, output: 1.50),
        "google:gemini-3-flash": Price(input: 0.50, cacheWrite: 0.50, cacheRead: 0.05, output: 3),
        "google:gemini-2.5-flash-lite": Price(input: 0.10, cacheWrite: 0.10, cacheRead: 0.01, output: 0.40),
        "minimax:MiniMax-M4": Price(input: 0.80, cacheWrite: 0.80, cacheRead: 0.05, output: 3.10),
        "minimax:MiniMax-M3.1-Flash": Price(input: 0.15, cacheWrite: 0.15, cacheRead: 0.015, output: 0.60),
        "minimax:MiniMax-M3": Price(input: 0.30, cacheWrite: 0.30, cacheRead: 0.06, output: 1.20),
    ]

    /// The price of `model` (`provider:model-id`), the owner file at `overrides` first. Nil for a model neither knows. O(entries).
    public static func price(for model: String, overrides: URL?) -> Price? {
        let owner = overrides.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: Price].self, from: $0) } ?? [:]
        return longest(model, in: owner) ?? longest(model, in: table)
    }

    /// What `usage` cost in US dollars on `model`, nil when its price is unknown.
    public static func cost(_ usage: TurnUsage, model: String, overrides: URL?) -> Double? {
        guard let price = price(for: model, overrides: overrides) else { return nil }
        let parts = [(usage.input, price.input), (usage.cacheWrite, price.cacheWrite), (usage.cacheRead, price.cacheRead), (usage.output, price.output)]
        return parts.reduce(0) { $0 + Double($1.0) * $1.1 } / 1_000_000
    }

    private static func longest(_ model: String, in prices: [String: Price]) -> Price? {
        prices.filter { model.hasPrefix($0.key) }.max { $0.key.count < $1.key.count }?.value
    }
}
