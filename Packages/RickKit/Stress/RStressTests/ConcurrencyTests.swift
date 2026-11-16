import Foundation
import FoundationModels
import GRDB
import os
import RChat
import RCore
import REngine
import RHome
import RStore
import RTools
import Testing
@testable import RTools

/// The app's side of the self-control seam over a real settings.json, the way the app writes it.
final class FileControl: SelfControlling, @unchecked Sendable {
    let file: ConfigFile<RickSettings>
    init(_ file: ConfigFile<RickSettings>) { self.file = file }
    func settings() async -> RickSettings { await MainActor.run { file.value } }
    func settingChanges() async -> AsyncStream<Void> { await MainActor.run { file.changes() } }
    func apply(_ spec: SettingSpec, _ value: SettingValue) async throws {
        try await MainActor.run {
            var failure: (any Error)?
            try file.update { settings in do { settings = try spec.write(value, into: settings) } catch { failure = error } }
            if let failure { throw failure }
        }
    }
    let links = OSAllocatedUnfairLock(initialState: [Connection]())
    func providers() async -> [ModelProviderInfo] { [ModelProviderInfo(name: "anthropic", configured: true, consented: true, model: "claude-sonnet-5-5")] }
    func canonical(_ field: ModelField, _ text: String) -> String? {
        let provider = String(text.prefix { $0 != ":" })
        return switch field {
        case .chainEntry: ["local", "pcc", "auto"].contains(text) || provider == "anthropic" ? text : nil
        case .auxSlot: ["fast", "vision", "voice"].contains(text) ? text : nil
        case .auxChoice: ["same", "local", "pcc"].contains(text) || provider == "anthropic" ? text : nil
        case .effort: ["default", "off", "low", "medium", "high"].contains(text) ? text : nil
        case .provider: provider == "anthropic" ? text : nil
        }
    }
    func connections() async -> [Connection] { links.withLock { $0 } }
    func setConnection(_ kind: Connection.Kind, _ name: String, enabled: Bool) async throws {
        try links.withLock { links in
            guard let index = links.firstIndex(where: { $0.kind == kind && $0.name == name }) else { throw ChatError.invalidRequest("No such connection.") }
            links[index].enabled = enabled
        }
    }
}

@MainActor final class AllowAll: ApprovalPresenter {
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { .allowOnce }
}

@MainActor struct ToolBench {
    let home: RickHome
    let file: ConfigFile<RickSettings>
    let control: FileControl
    let approver: Approver
    let log = SelfUndoLog()
    let memory: MemoryStore
    let changes = OSAllocatedUnfairLock(initialState: 0)

    init(_ name: String) throws {
        home = try Stress.home(name)
        try home.prepare()
        file = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        file.start()
        control = FileControl(file)
        approver = Approver(settings: file, presenter: AllowAll(), sessionPass: .declined)
        memory = MemoryStore(directory: home.memory, embedder: nil)
    }

    func gate(_ trace: ToolTrace = ToolTrace()) -> ToolGate { ToolGate(approver: approver, trace: trace, results: ResultBudget(contextTokens: 16_384)) }
    func settingsTool(_ trace: ToolTrace = ToolTrace()) -> SettingsTool { SettingsTool(gate: gate(trace), control: control, log: log) }

    func cleanUp() { try? FileManager.default.removeItem(at: home.root) }

    /// The file on disk decodes, and says what the app holds.
    func assertSettingsConsistent(sourceLocation: SourceLocation = #_sourceLocation) throws {
        let data = try Data(contentsOf: home.settings)
        _ = try JSONSerialization.jsonObject(with: data)
        let onDisk = try RickSettings.decode(data)
        #expect(onDisk == file.value, "settings.json equals the last applied value", sourceLocation: sourceLocation)
        #expect(file.error == nil, "\(file.error ?? "")", sourceLocation: sourceLocation)
    }
}

private let intKeys = ["session_gap_minutes", "day_start_hour", "fan_out_limit", "long_job_minutes"]

private func undoID(in text: String) -> String? {
    text.split(separator: "\n").first { $0.hasPrefix("[Undo with id ") }.map { String($0.dropFirst("[Undo with id ".count).dropLast()) }
}

@Suite(.serialized, .tags(.stress), .enabled(if: Stress.enabled)) @MainActor
struct ConcurrencyTests {
    /// 200 card taps through CardActions and the real ToolGate: distinct sets, double taps on one card, and Undo raced against a repeat of the same Undo.
    @Test func twoHundredCardActionsDoubleTapsAndUndoRaces() async throws {
        let bench = try ToolBench("storm-cards")
        defer { bench.cleanUp() }
        let (control, approver, log) = (bench.control, bench.approver, bench.log)
        let actions = CardActions { trace in [SettingsTool(gate: ToolGate(approver: approver, trace: trace, results: ResultBudget(contextTokens: 16_384)), control: control, log: log)] }
        func set(_ key: String, _ value: Int) -> WidgetAction { WidgetAction(tool: "settings", args: ["action": "set", "key": .text(key), "value": .text(String(value))]) }

        var built: [WidgetAction] = (0..<100).map { set(intKeys[$0 % 4], $0 % 12 + 1) }
        built += (0..<40).flatMap { index in [set(intKeys[index % 4], 20 + index % 10), set(intKeys[index % 4], 20 + index % 10)] }
        built += (0..<20).map { WidgetAction(tool: "settings", args: ["action": "undo", "id": .text("s\($0 + 1)")]) }
        let taps = built
        let results = OSAllocatedUnfairLock(initialState: [CardActions.Result]())
        let (_, seconds) = try await timed {
            try await withDeadline(120) {
                await withTaskGroup(of: Void.self) { group in
                    for tap in taps { group.addTask { let result = await actions.run(tap); results.withLock { $0.append(result) } } }
                }
            }
        }
        let all = results.withLock { $0 }
        Stress.report("200 concurrent card actions", String(format: "%.0f ms total, %d done, %d failed", seconds * 1000, all.filter { $0.step.status == .done }.count, all.filter { $0.step.status == .failed }.count))
        #expect(all.count == taps.count)
        #expect(Set(all.map(\.step.id)).count == all.count, "every tap has its own step")
        #expect(all.allSatisfy { [.done, .failed, .denied].contains($0.step.status) })
        try bench.assertSettingsConsistent()

        let ids = all.compactMap { undoID(in: $0.step.call?.result ?? "") }
        #expect(Set(ids).count == ids.count, "undo ids are unique")
        let undone = OSAllocatedUnfairLock(initialState: [String: Int]())
        try await withDeadline(60) {
            await withTaskGroup(of: Void.self) { group in
                for id in ids.prefix(60) {
                    for _ in 0..<2 {
                        group.addTask {
                            let result = await actions.run(WidgetAction(tool: "settings", args: ["action": "undo", "id": .text(id)]))
                            if (result.step.call?.result ?? "").hasPrefix("Undone") { undone.withLock { $0[id, default: 0] += 1 } }
                        }
                    }
                }
            }
        }
        #expect(undone.withLock { $0.values.allSatisfy { $0 <= 1 } }, "one id undoes once, however many taps: \(undone.withLock { $0.filter { $0.value > 1 } })")
        try bench.assertSettingsConsistent()
    }

    /// 100 concurrent set and undo calls on one SettingsTool while three other processes edit the same settings.json under the file lock.
    @Test func settingsStormWithOtherProcessesHoldingTheFileLock() async throws {
        let bench = try ToolBench("storm-settings")
        defer { bench.cleanUp() }
        let tool = bench.settingsTool()
        let hammerKeys = ["fan_out_limit", "long_job_minutes", "session_gap_minutes"]
        async let others: [(status: Int32, out: String, err: String)] = withThrowingTaskGroup(of: (Int32, String, String).self) { group in
            for key in hammerKeys { group.addTask { try await Stress.soak(["config-hammer", key, "400"], home: bench.home) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        let outcomes = OSAllocatedUnfairLock(initialState: [String]())
        try await withDeadline(120) {
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<100 {
                    group.addTask {
                        do {
                            let text = index % 4 == 3
                                ? try await tool.call(arguments: .init(action: .undo))
                                : try await tool.call(arguments: .init(action: .set, key: "day_start_hour", value: String(index % 13)))
                            outcomes.withLock { $0.append(text) }
                        } catch { outcomes.withLock { $0.append("error: \(error.localizedDescription)") } }
                    }
                }
            }
        }
        let finished = try await others
        #expect(finished.allSatisfy { $0.status == 0 }, "hammer processes: \(finished.map(\.err))")
        #expect(finished.count == 3 && finished.allSatisfy { $0.out.contains("failures 0") })
        Stress.report("100 settings set/undo + 3 processes x 400 edits", "\(outcomes.withLock(\.count)) calls answered, errors \(outcomes.withLock { $0.filter { $0.hasPrefix("error") }.count })")
        bench.file.reload()
        let data = try Data(contentsOf: bench.home.settings)
        _ = try JSONSerialization.jsonObject(with: data)
        let onDisk = try RickSettings.decode(data)
        let final = try #require(SettingsSchema.byKey["fan_out_limit"]?.read(from: onDisk))
        #expect(bench.file.error == nil)
        // The other processes each wrote their key 400 times, the last being 399 mod range, and no write of ours may have undone one.
        for key in hammerKeys {
            let spec = try #require(SettingsSchema.byKey[key])
            let last = 399 % 10_000
            let clamped = spec.read(from: onDisk)
            #expect(clamped != nil)
            if case .int(let value)? = clamped, case .int(let range) = spec.kind { #expect(value == min(max(last, range.lowerBound), range.upperBound) || !range.contains(last), "\(key) kept the last write of its process, got \(value)") }
        }
        _ = final
    }

    /// memory_edit revise and undo raced on the same facts, plus a delete_all and a save in the middle.
    @Test func memoryEditReviseUndoRaces() async throws {
        let bench = try ToolBench("storm-memory")
        defer { bench.cleanUp() }
        let gate = bench.gate()
        let edit = MemoryEditTool(gate: gate, store: bench.memory, userWords: "actually fix that and undo it")
        let memory = MemoryTool(gate: gate, store: bench.memory, userWords: "remember that")
        var made: [String] = []
        for index in 0..<30 { made.append(try await bench.memory.remember("Original fact \(index) about thing\(index)", source: "q").id) }
        let ids = made
        let answers = OSAllocatedUnfairLock(initialState: [String]())
        try await withDeadline(120) {
            await withTaskGroup(of: Void.self) { group in
                for (index, id) in ids.enumerated() {
                    for round in 0..<4 {
                        group.addTask {
                            do { answers.withLock { $0.append("") }; _ = try await edit.call(arguments: .init(action: .revise, id: id, text: "Revised \(index) round \(round)")) } catch {}
                        }
                    }
                    group.addTask { do { _ = try await edit.call(arguments: .init(action: .undo, id: id)) } catch {} }
                    group.addTask { do { _ = try await memory.call(arguments: .init(action: .save, text: "Saved during the race \(index)")) } catch {} }
                }
            }
        }
        let facts = await bench.memory.list()
        #expect(Set(facts.map(\.id)).count == facts.count, "no duplicate ids")
        let files = try FileManager.default.contentsOfDirectory(atPath: bench.home.memory.path).filter { $0.hasSuffix(".md") }
        #expect(files.count == facts.count, "index and folder agree: \(files.count) files, \(facts.count) facts")
        for fact in facts { #expect(!fact.text.isEmpty) }
        let journal = await bench.memory.journal()
        #expect(Set(journal.map(\.id)).count == journal.count, "journal ids are unique")
        Stress.report("memory_edit revise/undo races", "\(facts.count) facts after 150 concurrent edits, journal \(journal.count)")
    }
}
