import RComputer
@testable import Rick
import Foundation
import RChat
import REngine
import RHome
import RModels
import RStore
import XCTest

/// What a typed Notch turn costs to prepare on a home the size of a real one: a cloud route with a key, a long conversation, memory, routines, skills and several MCP servers that would take 30 s to answer.
/// Skipped unless `TEST_RUNNER_RICK_LATENCY_BENCH=1` is set for xcodebuild. Each line starts with `BENCH`; the spans inside a turn are collected with `Perf.observe` and asserted against `RickLimits.Budget`.
@MainActor
final class TurnPreparationBenchTests: XCTestCase {
    private static func percentiles(_ samples: [Double]) -> String {
        let sorted = samples.sorted()
        func at(_ q: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))] }
        return String(format: "n=%d p50 %.1f ms p95 %.1f ms max %.1f ms", sorted.count, at(0.5), at(0.95), sorted.last ?? 0)
    }

    private static func percentile(_ samples: [Double], _ q: Double) -> Double {
        let sorted = samples.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
    }

    private static func p95(_ samples: [Double]) -> Double { percentile(samples, 0.95) }

    private nonisolated static func ms(_ duration: Duration) -> Double { Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15 }

    private static func milliseconds(_ work: () async throws -> Void) async rethrows -> Double {
        let start = ContinuousClock.now
        try await work()
        return ms(ContinuousClock.now - start)
    }

    /// Every span that ends while it is set, by name, in milliseconds.
    private final class Spans: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [String: [Double]] = [:]
        func add(_ name: String, _ elapsed: Duration) { lock.withLock { samples[name, default: []].append(TurnPreparationBenchTests.ms(elapsed)) } }
        func take() -> [String: [Double]] { lock.withLock { defer { samples = [:] }; return samples } }
    }

    private static let topics = ["cats", "travel plans", "work meetings", "recipes", "music"]

    private func seededCore(in home: RickHome, facts: Int) async throws -> RickCore {
        try home.prepare()
        for (name, about) in [("trip-planner", "Plan a trip with flights, hotels and a day by day list."), ("weekly-review", "Summarize the week from notes and the calendar."), ("inbox-triage", "Sort the inbox into answer now, later and ignore.")] {
            let folder = home.skills.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "---\nname: \(name)\ndescription: \(about)\n---\nFollow the steps for \(name) and keep the answer short.\n".write(to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        core.screenHint = { "" }
        let servers = (1...5).map { #""slow\#($0)": {"command": "/bin/sleep", "args": ["30"]}"# }.joined(separator: ",")
        try await core.addMCPs(#"{"mcpServers": {\#(servers)}}"#)
        try await core.load()
        for n in 0..<12 { _ = try await core.routineStore.add(RoutineDraft(name: "Routine \(n)", prompt: "Check on item \(n) and tell me briefly.", schedule: .daily(hour: 6 + n, minute: 0, weekdays: [2, 3, 4, 5, 6]))) }
        let memory = try XCTUnwrap(core.toolSystem.memory)
        for n in 0..<facts { _ = try await memory.remember("The user's note number \(n) is about \(Self.topics[n % 5]) on day \(n).", source: "bench \(n)") }
        try core.setModelChain([ChainEntry(route: .cloud(.anthropic)), ChainEntry(route: .local)])
        try core.connect(.anthropic, key: "sk-bench-\(UUID().uuidString)")
        return core
    }

    /// Sixty-one chats of replies is a long conversation: what one turn carries is its own history.
    private static func history(messages: Int) -> [NeutralMessage] {
        (0..<messages).map { n in
            n % 2 == 0 ? .user("what did I decide about \(topics[n % 5]) on day \(n)") : NeutralMessage(role: .assistant, content: [.text("You decided to keep \(topics[n % 5]) for later, and to revisit it on day \(n). " + String(repeating: "Details. ", count: 40))])
        }
    }

    func testPreparingATypedTurn() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RICK_LATENCY_BENCH"] == "1", "set TEST_RUNNER_RICK_LATENCY_BENCH=1")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-prep-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        var core: RickCore!
        let made = try await Self.milliseconds { core = try await seededCore(in: home, facts: 120) }
        print(String(format: "BENCH seeded RickCore %.1f ms", made))
        let memory = try XCTUnwrap(core.toolSystem.memory)
        let warmed = await Self.milliseconds { core.warmForTurn(); await memory.warm() }
        print(String(format: "BENCH warmForTurn + memory.warm facts=120 %.1f ms", warmed))
        core.refreshModelStatus()
        let history = Self.history(messages: 60)
        let spans = Spans()
        Perf.observe { spans.add($0, $1) }
        defer { Perf.observe(nil) }
        func words(_ n: Int) -> String { "what did I decide about \(Self.topics[n % 5]) on day \(n) last week" }
        // The first turns read the cloud model list and the installed apps once, as the first turn after launch does; they are not part of the steady state.
        for n in 0..<2 { _ = try? await core.prepareTurn(TurnJob(taskID: nil, source: .notch, prompt: words(n), userWords: words(n), history: history)) }
        _ = spans.take()
        var preps: [Double] = []
        for n in 0..<20 {
            guard core.canChat else { break }
            preps.append(try await Self.milliseconds { _ = try await core.prepareTurn(TurnJob(taskID: nil, source: .notch, prompt: words(n), userWords: words(n), history: history)) })
        }
        let seen = spans.take()
        for name in seen.keys.sorted() { print("BENCH span \(name.padding(toLength: 14, withPad: " ", startingAt: 0)) \(Self.percentiles(seen[name] ?? []))") }
        guard !preps.isEmpty else { print("BENCH prepareTurn  skipped: the on-device model is not available in this run"); return }
        print("BENCH prepareTurn  \(Self.percentiles(preps))")
        XCTAssertLessThanOrEqual(Self.p95(preps), Self.ms(RickLimits.Budget.turnPrep), "turn.prep p95")
        for (name, budget) in [("turn.catalog", RickLimits.Budget.turnCatalog), ("model.plan", RickLimits.Budget.modelPlan), ("turn.prompt", RickLimits.Budget.turnPrompt)] {
            XCTAssertLessThanOrEqual(Self.p95(seen[name] ?? [0]), Self.ms(budget), "\(name) p95")
        }
    }

    /// The Notch renders while a typed turn is prepared. This holds the main actor in 12 ms frames, as a panel animating does, and shows what a turn that has to resume on it pays: the kit's own awaits must not queue behind a frame each.
    func testPreparingATypedTurnWhileTheMainActorIsBusy() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RICK_LATENCY_BENCH"] == "1", "set TEST_RUNNER_RICK_LATENCY_BENCH=1")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-busy-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try await seededCore(in: RickHome(root: root), facts: 120)
        core.warmForTurn()
        await core.toolSystem.memory?.warm()
        core.refreshModelStatus()
        let history = Self.history(messages: 60)
        let spans = Spans()
        Perf.observe { spans.add($0, $1) }
        defer { Perf.observe(nil) }
        func words(_ n: Int) -> String { "what did I decide about \(Self.topics[n % 5]) on day \(n) last week" }
        for n in 0..<2 { _ = try? await core.prepareTurn(TurnJob(taskID: nil, source: .notch, prompt: words(n), userWords: words(n), history: history)) }
        guard core.canChat else { print("BENCH busy skipped: the on-device model is not available in this run"); return }
        _ = spans.take()
        let frames = Task { @MainActor in
            while !Task.isCancelled {
                let end = ContinuousClock.now + .milliseconds(12)
                while ContinuousClock.now < end {}
                await Task.yield()
            }
        }
        var preps: [Double] = []
        for n in 0..<20 {
            preps.append(try await Self.milliseconds { _ = try await core.prepareTurn(TurnJob(taskID: nil, source: .notch, prompt: words(n), userWords: words(n), history: history)) })
        }
        frames.cancel()
        let seen = spans.take()
        for name in seen.keys.sorted() { print("BENCH busy span \(name.padding(toLength: 14, withPad: " ", startingAt: 0)) \(Self.percentiles(seen[name] ?? []))") }
        print("BENCH busy prepareTurn \(Self.percentiles(preps))")
        // Measured with 12 ms frames: p50 92 ms when the kit's own awaits each queued behind one, 39 ms with the two resumes that remain.
        XCTAssertLessThanOrEqual(Self.percentile(seen["turn.kit"] ?? [0], 0.5), 70, "turn.kit p50 behind a busy main actor")
    }

    /// Each panel open asks for a warm-up of the on-device session. This opens the panel ten times on a cloud route and on an on-device one, and shows what that costs:
    /// the time of an open's warm-up, how many opens built a prompt and tools, and whether any of what a turn gathers ran for it.
    func testOpeningThePanelWarmsTheSessionOnce() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RICK_LATENCY_BENCH"] == "1", "set TEST_RUNNER_RICK_LATENCY_BENCH=1")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-open-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try await seededCore(in: RickHome(root: root), facts: 120)
        core.warmForTurn()
        await core.toolSystem.memory?.warm()
        core.refreshModelStatus()
        guard core.canChat else { print("BENCH open skipped: the on-device model is not available in this run"); return }
        try core.setConsent(.anthropic, granted: true)
        for (label, chain, warms) in [("cloud first", [ChainEntry(route: .cloud(.anthropic)), ChainEntry(route: .local)], false), ("on-device", [ChainEntry(route: .local)], true)] {
            try core.setModelChain(chain)
            let local = core.deferredModel()
            let first = core.router(choice: nil).plan(.init(tokens: 0, images: false), localWindow: local.backend.contextSize, localSeesImages: local.seesImages).targets.first
            let (built, spans) = (core.sessionWarmBuilds, Spans())
            Perf.observe { spans.add($0, $1) }
            var opens: [Double] = []
            for _ in 0..<10 { opens.append(try await Self.milliseconds { await core.prewarmSession { true }?.value }) }
            Perf.observe(nil)
            let builds = core.sessionWarmBuilds - built
            print("BENCH open [\(label)] first target \(first.map(String.init(describing:)) ?? "none") warm-ups built \(builds) of 10 opens, \(Self.percentiles(opens)), turn.gather ran \(spans.take()["turn.gather"]?.count ?? 0) times")
            XCTAssertEqual(builds, warms ? 1 : 0, label)
        }
    }

    func testLaunchingTheSources() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RICK_LATENCY_BENCH"] == "1", "set TEST_RUNNER_RICK_LATENCY_BENCH=1")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-sources-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        var started: [Double] = []
        for round in 0..<3 {
            var opened: Bool?
            started.append(try await Self.milliseconds {
                let service = await Perf.measure(.launchSources) { await SourcesLive.start(core: core, home: home, meetings: nil) }
                opened = service != nil
                await service?.shutdown()
            })
            XCTAssertEqual(opened, true, "round \(round)")
        }
        print("BENCH launch.sources \(Self.percentiles(started))")
        XCTAssertLessThanOrEqual(Self.p95(started), Self.ms(RickLimits.Budget.launchSources), "launch.sources p95")
    }
}
