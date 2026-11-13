import Foundation
import os

/// Timed spans for the paths that decide how fast Rick feels. Each span shows in Instruments as a signpost interval and,
/// when it runs 50 ms or more, goes over its budget, or `RICK_PERF=all` is set, as one log line that `evals/latency.py` reads:
///
///     perf <name> <ms> ms [budget <ms>] [k=v ...]
///
/// Names are static and tokens are plain values, so a span that logs nothing allocates nothing. `detail` runs only when a line or an enabled signpost needs it.
public enum Perf {
    /// One kind of timed work. A budget is the time it should stay under; none means the time varies too much to judge.
    public struct Span: Sendable {
        public let name: StaticString
        let budget: Duration?
        init(_ name: StaticString, budget: Duration? = nil) { self.name = name; self.budget = budget }

        public static let launchTotal = Span("launch.total", budget: RickLimits.Budget.launchTotal)
        public static let launchHomePrepare = Span("launch.home.prepare", budget: RickLimits.Budget.launchHomePrepare)
        public static let launchMigrate = Span("launch.migrate", budget: RickLimits.Budget.launchMigrate)
        public static let launchCoreLoad = Span("launch.core.load", budget: RickLimits.Budget.launchCoreLoad)
        public static let launchPrefetchModels = Span("launch.prefetchModels", budget: RickLimits.Budget.launchPrefetchModels)
        public static let launchSources = Span("launch.sources", budget: RickLimits.Budget.launchSources)
        /// One indexing pass of one personal source, with `source=<name>` as its detail. It varies with how much is new.
        public static let sourcesPass = Span("sources.pass")
        /// Reading the on-device model's availability, about 13 ms each for its context size and name.
        public static let modelStatus = Span("model.status", budget: RickLimits.Budget.modelStatus)
        /// One scheduler tick: what is due, claimed and launched.
        public static let schedulerTick = Span("scheduler.tick", budget: RickLimits.Budget.schedulerTick)
        public static let turnPrep = Span("turn.prep", budget: RickLimits.Budget.turnPrep)
        public static let turnPrompt = Span("turn.prompt", budget: RickLimits.Budget.turnPrompt)
        public static let turnDefer = Span("turn.defer", budget: RickLimits.Budget.turnDefer)
        public static let turnCatalog = Span("turn.catalog", budget: RickLimits.Budget.turnCatalog)
        public static let turnEstimate = Span("turn.estimate", budget: RickLimits.Budget.turnEstimate)
        public static let modelPlan = Span("model.plan", budget: RickLimits.Budget.modelPlan)
        /// One tool call, with `tool=<name>` as its detail. It has no budget: tools differ widely in cost (n=2, 17 ms p50, 76 ms p95).
        public static let toolCall = Span("tool.call")
        public static let computerAX = Span("computer.ax", budget: RickLimits.Budget.computerAX)
        public static let computerCapture = Span("computer.capture", budget: RickLimits.Budget.computerCapture)
        public static let dbStatement = Span("db.statement", budget: RickLimits.Budget.dbStatement)
        public static let configLock = Span("config.lock", budget: RickLimits.Budget.configLock)
        public static let mcpStart = Span("mcp.start", budget: RickLimits.Budget.mcpStart)
        public static let uiMarkdown = Span("ui.markdown", budget: RickLimits.Budget.uiFrame)
        public static let uiFlush = Span("ui.flush", budget: RickLimits.Budget.uiFrame)
        public static let memorySearch = Span("memory.search", budget: RickLimits.Budget.memorySearch)
        public static let memoryWarm = Span("memory.warm", budget: RickLimits.Budget.memoryWarm)
    }

    /// An open span, to pass to `end`. Hold it across awaits freely.
    public struct Token: Sendable {
        let span: Span
        let start: ContinuousClock.Instant
        let state: OSSignpostIntervalState
    }

    private static let signposter = OSSignposter(subsystem: RickLog.subsystem, category: "perf")
    private static let breachCounts = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])
    /// Read once: `RICK_PERF=all` logs every span, to collect the samples budgets are set from.
    static let logAll = ProcessInfo.processInfo.environment["RICK_PERF"] == "all"

    /// Opens a span. `detail` goes to the signpost only, and runs only when a signpost listener is attached.
    public static func begin(_ span: Span, _ detail: @autoclosure () -> String = "") -> Token {
        let id = signposter.makeSignpostID()
        let state: OSSignpostIntervalState
        if signposter.isEnabled {
            let text = detail()
            state = signposter.beginInterval(span.name, id: id, "\(text, privacy: .public)")
        } else { state = signposter.beginInterval(span.name, id: id) }
        return Token(span: span, start: .now, state: state)
    }

    /// Closes a span. `detail` goes to the log line and the signpost, and runs only when one needs it.
    public static func end(_ token: Token, _ detail: @autoclosure () -> String = "") {
        let elapsed = ContinuousClock.now - token.start
        if signposter.isEnabled {
            let text = detail()
            signposter.endInterval(token.span.name, token.state, "\(text, privacy: .public)")
        } else { signposter.endInterval(token.span.name, token.state) }
        record(token.span, elapsed: elapsed, detail: detail)
    }

    /// Times `body`, which may throw; the span closes either way.
    public static func measure<T>(isolation: isolated (any Actor)? = #isolation, _ span: Span, _ detail: @autoclosure () -> String = "", _ body: () async throws -> T) async rethrows -> T {
        let token = begin(span, detail())
        defer { end(token, detail()) }
        return try await body()
    }

    /// How many times `span` ran over its budget since launch. O(1).
    public static func breaches(of span: Span) -> Int { breachCounts.withLock { $0["\(span.name)"] ?? 0 } }

    /// The sink behind `end`: counts a breach and logs the line when one is due. Returns the line, nil when quiet, so tests need no clock or log file.
    @discardableResult
    static func record(_ span: Span, elapsed: Duration, detail: () -> String = { "" }, logAll: Bool = Perf.logAll) -> String? {
        let over = span.budget.map { elapsed > $0 } ?? false
        if over { breachCounts.withLock { $0["\(span.name)", default: 0] += 1 } }
        guard over || logAll || elapsed >= RickLimits.Budget.logFloor else { return nil }
        var line = "perf \(span.name) \(milliseconds(elapsed)) ms"
        if let budget = span.budget { line += " budget \(milliseconds(budget))" }
        let extra = detail()
        if !extra.isEmpty { line += " " + extra }
        if over { RickLog.notice(line) } else { RickLog.info(line) }
        return line
    }

    private static func milliseconds(_ duration: Duration) -> String {
        let parts = duration.components
        return String(format: "%.1f", Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)
    }
}
