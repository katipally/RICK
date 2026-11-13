import Foundation

/// Tunables that more than one module reads, or that a person can see. A value used by one module stays next to its owner.
public enum RickLimits {
    public enum Tokens {
        /// Characters per token for every estimate in Rick. Measured: no (rule of thumb for English and code; the provider counts exactly).
        public static let charactersPerToken = 3.5
        public static func tokens(characters: Double) -> Double { characters / charactersPerToken }
        public static func characters(tokens: Double) -> Double { tokens * charactersPerToken }
    }

    /// Each share is a fraction of the model's context window, so a small window shrinks every budget with it.
    public enum Context {
        /// The window to assume when the active model's is unknown: Apple's 8K. Measured: no.
        public static let defaultWindow = 8_192
        /// Tokens the direct tool definitions may take: 1/8 of the window.
        public static func tools(window: Int) -> Int { window / 8 }
        /// Characters one tool result may take: 1/8 of the window.
        public static func results(window: Int) -> Int { Int(Tokens.characters(tokens: Double(window) / 8)) }
        /// Characters one `@` mention may take: 1/4 of the window.
        public static func mentions(window: Int) -> Int { Int(Tokens.characters(tokens: Double(window) / 4)) }
        /// Tokens a reply may take: 1/4 of the window.
        public static func replyCeiling(window: Int) -> Int { window / 4 }
        /// Tokens the App CLI index may take in the system prompt: 1/4 of the window, at most 2,000.
        public static func appToolOutput(window: Int) -> Int { min(2_000, window / 4) }
    }

    public enum Timeouts {
        /// How long a cloud request may stay silent before its first line. Measured: no.
        public static let firstLine = Duration.seconds(25)
        /// The same for a wire that sends nothing before its first chunk, so a long prefill is not mistaken for a stuck request. Measured: no.
        public static let silentFirstLine = Duration.seconds(60)
        /// How long a memory search may spend embedding before it settles for shared words. Measured: yes (2026-11, NLEmbedding query on an M-series Mac).
        public static let embed = Duration.milliseconds(250)
        /// How long an App CLI command may run when the model does not say, and the most it may ask for.
        public static let appCommand = Duration.seconds(30), appCommandMax = Duration.seconds(120)
        /// How long a config edit waits for another process holding the file's lock before going ahead without it.
        public static let configLock = Duration.seconds(1)
    }

    /// Time budgets for `Perf` spans, set from the p95 x 1.25 of a `RICK_PERF=all` run (3 launches, 3 turns, 769 db statements; see `evals/latency.py`), rounded up. A span with too few samples keeps its placeholder target.
    public enum Budget {
        /// A span at least this long is always logged, over budget or not.
        public static let logFloor = Duration.milliseconds(50)
        /// Measured: n=3, p95 858 ms, in budget. Placeholder target.
        public static let launchTotal = Duration.milliseconds(1_500)
        /// Measured: no. Placeholder target.
        public static let launchHomePrepare = Duration.milliseconds(100)
        /// Measured: n=3, p95 9.5 ms, in budget. Placeholder target.
        public static let launchMigrate = Duration.milliseconds(100)
        /// Measured: n=3, p95 235 ms, in budget. Placeholder target.
        public static let launchCoreLoad = Duration.milliseconds(300)
        /// Measured: n=3, p95 379 ms, in budget. Placeholder target.
        public static let launchPrefetchModels = Duration.milliseconds(500)
        /// Measured: n=3, p95 156 ms, in budget. Placeholder target.
        public static let launchSources = Duration.milliseconds(300)
        /// The warm target, kept on purpose: the one cold sample (324 ms, n=3) paid for the memory model, which `Perf.Span.memoryWarm` now loads when the panel opens or the push-to-talk key goes down.
        public static let turnPrep = Duration.milliseconds(150)
        /// Measured: n=15, p95 89 ms (one cold outlier, p50 3 ms), x 1.25 = 111, rounded up.
        public static let turnPrompt = Duration.milliseconds(115)
        /// Measured: n=15, p95 5.8 ms, x 1.25 = 7.3, rounded up to a floor that scheduling jitter on a loaded Mac stays under.
        public static let turnDefer = Duration.milliseconds(10)
        /// Measured: n=15, p95 4.9 ms, x 1.25 = 6.1, rounded up to the same floor.
        public static let turnCatalog = Duration.milliseconds(10)
        /// Measured: no (never sampled). Placeholder target.
        public static let turnEstimate = Duration.milliseconds(20)
        /// Measured: n=21, p95 4.7 ms, x 1.25 = 5.9, rounded up to the same floor.
        public static let modelPlan = Duration.milliseconds(10)
        /// Measured: no. Placeholder target.
        public static let computerAX = Duration.milliseconds(500)
        /// Measured: no. Placeholder target.
        public static let computerCapture = Duration.milliseconds(300)
        /// Measured: n=769, p95 0.3 ms, max 12 ms. Kept far above p95 x 1.25 (0.4 ms): the budget catches a statement that went pathological, not jitter.
        public static let dbStatement = Duration.milliseconds(50)
        /// Measured: no. Placeholder target.
        public static let configLock = Duration.milliseconds(100)
        /// Measured: no. Placeholder target.
        public static let mcpStart = Duration.milliseconds(2_000)
        /// One 60 Hz frame. Measured: no.
        public static let uiFrame = Duration.milliseconds(16)
        /// Measured: n=9, p95 238 ms (the cold first search that loads the embedding model; later ones p50 6.4 ms). Stays under `Timeouts.embed`.
        public static let memorySearch = Duration.milliseconds(350)
        /// Measured: n=6, p95 55 ms x 1.25 = 69, with an empty store (facts=0). It grows with the facts to embed, so a large store may breach this; the value is the empty-store cost.
        public static let memoryWarm = Duration.milliseconds(100)
        /// Measured: n=8, p95 188 ms (the first read of the on-device model's availability; p50 1.4 ms) x 1.25 = 236, rounded up.
        public static let modelStatus = Duration.milliseconds(250)
        /// Measured: n=3, p95 2.0 ms. Too few samples to trust p95 x 1.25 (2.5 ms), so a floor of 10 ms.
        public static let schedulerTick = Duration.milliseconds(10)
    }
}
