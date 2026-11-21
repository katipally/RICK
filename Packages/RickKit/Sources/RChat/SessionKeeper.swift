import Foundation
import FoundationModels
import os

/// Apple's key-value cache belongs to the session object, and a session rebuilt from a transcript starts without one. So a turn keeps one
/// session across its rounds, and the last one is parked for the next turn when the model and the tool definitions are the same.
/// A reused session gets the transcript Rick built in place of its own, and the model keeps its cache up to the first entry that differs.
/// Counting tokens with the model drops that cache, so a transcript far below its limit is judged by the tokens per character the model
/// reported for its last request, which the parked session carries to the next turn. Until it has reported one, two characters stand for a token.
/// A parked session holds the last conversation, images included, so it is let go after an idle period or when the system is short of memory.
final class SessionKeeper: Sendable {
    static let shared: SessionKeeper = {
        let keeper = SessionKeeper()
        keeper.dropOnMemoryPressure()
        return keeper
    }()

    private static let unknownDensity = 0.5
    /// A warm-up is a hint, so a caller that asks every few moments gets one per this long, however often the tools or system text change.
    private static let warmSpacing = Duration.seconds(60)

    struct Key: Hashable, @unchecked Sendable {
        var model: AnyHashable
        var tools: [String]

        init(_ model: some LanguageModel, _ tools: [any Tool]) {
            self.model = model.executorConfiguration
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            self.tools = tools.map { tool in
                let schema = (try? encoder.encode(tool.parameters)).map { String(decoding: $0, as: UTF8.self) } ?? ""
                return [tool.name, tool.description, String(tool.includesSchemaInInstructions), schema].joined(separator: "\u{0}")
            }
        }
    }

    private enum Pressure { case normal, warning, critical }

    private static let normalLevel: Int32 = 1

    /// `kern.memorystatus_vm_pressure_level`: 1 normal, 2 warning, 4 critical.
    private static func systemLevel() -> Int32 {
        var level = normalLevel, size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 ? level : normalLevel
    }

    private struct State {
        var parked: (key: Key, session: LanguageModelSession, density: Double)?
        var running = 0
        var idle = Duration.seconds(600)
        var expiry: Task<Void, Never>?
        var generation = 0
        var source: (any DispatchSourceMemoryPressure)?
        var pressure = Pressure.normal
        var warmedAt: ContinuousClock.Instant?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// What one turn holds: the shims it shows the model, and the session its rounds share.
    final class Lease: Sendable {
        let tools: [YieldShim]
        fileprivate let key: Key
        private let keeper: SessionKeeper
        private let held: OSAllocatedUnfairLock<LanguageModelSession?>
        private let density: OSAllocatedUnfairLock<Double>
        private let toolCharacters: Int

        fileprivate init(_ keeper: SessionKeeper, model: some LanguageModel, tools: [any Tool]) {
            self.tools = tools.map { YieldShim(base: $0) }
            self.keeper = keeper
            key = Key(model, tools)
            toolCharacters = key.tools.reduce(0) { $0 + $1.utf8.count }
            let parked = keeper.checkOut(key)
            held = .init(initialState: parked?.session)
            density = .init(initialState: parked?.density ?? SessionKeeper.unknownDensity)
        }

        /// The kept session, now holding `entries`, or nil when the round needs a new one.
        func take(_ entries: [Transcript.Entry]) -> LanguageModelSession? {
            let session = held.withLock { session in defer { session = nil }; return session }
            session?.transcript = Transcript(entries: entries)
            return session
        }

        func keep(_ session: LanguageModelSession) { held.withLock { $0 = session } }

        /// For a round that is rolled back: FoundationModels traps when its response task reads a session whose transcript was cut shorter, so that session is not reused.
        func discard() { held.withLock { $0 = nil } }

        /// Tools loaded after the turn began, which the kept session was not built with.
        private let loaded = OSAllocatedUnfairLock<[YieldShim]>(initialState: [])

        /// What the model is shown: the leased tools and any loaded since.
        var listed: [YieldShim] { tools + loaded.withLock { $0 } }

        /// Adds tools the model may call from the next round. The kept session lists the old set, so it is dropped, and nothing is parked at the end: the next turn starts from the tools it was given.
        func load(_ more: [any Tool]) {
            let known = Set(listed.map(\.name))
            let fresh = more.filter { !known.contains($0.name) }
            guard !fresh.isEmpty else { return }
            loaded.withLock { $0 += fresh.map { YieldShim(base: $0) } }
            held.withLock { $0 = nil }
        }

        /// Learns tokens per character from a request of `entries` that the model counted as `tokens`.
        func record(tokens: Int, of entries: [Transcript.Entry]) {
            guard let characters = Self.characters(of: entries) else { return }
            density.withLock { $0 = Double(tokens) / Double(max(characters + toolCharacters, 1)) }
        }

        /// True when `entries` and the tools stay under `limit` tokens by a wide margin at the learned density, so no exact count is needed.
        /// False with an attachment in `entries`, whose tokens do not follow its size. O(size of the entries).
        func fits(_ entries: [Transcript.Entry], limit: Int) -> Bool {
            guard let characters = Self.characters(of: entries) else { return false }
            return Double(characters + toolCharacters) * density.withLock { $0 } * 1.25 <= Double(limit)
        }

        func end() { keeper.checkIn(key, loaded.withLock { $0.isEmpty } ? held.withLock { $0 } : nil, density: density.withLock { $0 }) }

        private static func characters(of entries: [Transcript.Entry]) -> Int? {
            var total = 0
            for entry in entries {
                let segments: [Transcript.Segment]
                switch entry {
                case .instructions(let value): segments = value.segments
                case .prompt(let value): segments = value.segments
                case .response(let value): segments = value.segments
                case .reasoning(let value): segments = value.segments
                case .toolOutput(let value): segments = value.segments
                case .toolCalls(let calls): total += calls.reduce(0) { $0 + $1.toolName.utf8.count + $1.arguments.jsonString.utf8.count }; continue
                case .data: return nil
                @unknown default: return nil
                }
                for segment in segments {
                    switch segment {
                    case .text(let text): total += text.content.utf8.count
                    case .attachment: return nil
                    default: total += String(describing: segment).utf8.count
                    }
                }
            }
            return total
        }
    }

    var isRunning: Bool { state.withLock { $0.running > 0 } }
    var holdsSession: Bool { state.withLock { $0.parked != nil } }
    /// True when the parked session is the one a turn on `model` with `tools` would take.
    func holdsSession(model: some LanguageModel, tools: [any Tool]) -> Bool {
        let key = Key(model, tools)
        return state.withLock { $0.parked?.key == key }
    }
    /// True from a memory warning until the system reports normal again. The system refuses new work to the model while it lasts.
    /// The system's own level is read as well as the last event, because a source reports changes, not the level it starts at.
    var isUnderPressure: Bool { state.withLock { $0.pressure != .normal } || Self.systemLevel() > Self.normalLevel }
    var isCritical: Bool { state.withLock { $0.pressure == .critical } }

    func lease(model: some LanguageModel, tools: [any Tool]) -> Lease { Lease(self, model: model, tools: tools) }

    /// How long a parked session waits for the next turn before it is dropped.
    func keepParked(for idle: Duration) { state.withLock { $0.idle = idle } }

    private func dropOnMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self, weak source] in
            guard let self, let event = source?.data else { return }
            let level: Pressure = event.contains(.critical) ? .critical : event.contains(.warning) ? .warning : .normal
            state.withLock { $0.pressure = level }
            if level != .normal { dropParked() }
        }
        source.resume()
        state.withLock { $0.source = source }
    }

    /// Drops the parked session. A running turn keeps the one it holds.
    func dropParked() {
        state.withLock { state in
            state.parked = nil
            state.expiry?.cancel()
        }
    }

    private func checkOut(_ key: Key) -> (session: LanguageModelSession, density: Double)? {
        state.withLock { state in
            state.running += 1
            guard let parked = state.parked, parked.key == key else { return nil }
            state.parked = nil
            state.expiry?.cancel()
            return (parked.session, parked.density)
        }
    }

    private func checkIn(_ key: Key, _ session: LanguageModelSession?, density: Double) {
        state.withLock { state in
            state.running -= 1
            if let session, !session.isResponding { park(&state, key, session, density) }
        }
    }

    /// Parks a session and starts its idle clock, replacing the clock of the one before. O(1).
    private func park(_ state: inout State, _ key: Key, _ session: LanguageModelSession, _ density: Double) {
        state.parked = (key, session, density)
        state.generation += 1
        let (generation, idle) = (state.generation, state.idle)
        state.expiry?.cancel()
        state.expiry = Task { [weak self] in
            try? await Task.sleep(for: idle)
            guard !Task.isCancelled else { return }
            self?.state.withLock { if $0.generation == generation { $0.parked = nil } }
        }
    }

    /// Warms the session the next turn takes, which pays off when the turn starts a second or two later. Does nothing while a turn runs,
    /// while the system is short of memory (it refuses the request), when the parked session is already warm (one that prewarm made was warmed then, and one a turn parked has run), when the gate is closed,
    /// or within a minute of the last warm-up. Returns whether the session parked for this model and these tools is warm now.
    /// Without a prompt prefix the warmed cache cut the first token of a reply from about 1 s to about 0.45 s; with one it did not.
    @discardableResult
    func prewarm(model: some LanguageModel, system: String, tools: [any Tool]) -> Bool {
        guard OnDeviceGate.shared.isOpen else { return false }
        let key = Key(model, tools)
        let (session, warm) = state.withLock { state -> (LanguageModelSession?, Bool) in
            guard state.running == 0, state.pressure == .normal else { return (nil, false) }
            if let parked = state.parked, parked.key == key { return (nil, true) }
            if let warmedAt = state.warmedAt, warmedAt.duration(to: .now) < Self.warmSpacing { return (nil, false) }
            state.warmedAt = .now
            let instructions = Transcript.Entry.instructions(.init(segments: [.text(.init(content: system))], toolDefinitions: []))
            let made = TurnLoop.session(model, tools.map { YieldShim(base: $0) }, [instructions])
            park(&state, key, made, Self.unknownDensity)
            return (made, true)
        }
        session?.prewarm()
        return warm
    }
}
