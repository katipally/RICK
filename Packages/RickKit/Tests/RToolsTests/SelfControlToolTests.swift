import Foundation
import FoundationModels
import os
import Testing
@testable import RChat
import RHome
@testable import RTools

/// The app's side of the seam, held in memory. Settings go through the real schema, so a write behaves as it does in the app. Tests drive it from one task.
final class FakeControl: SelfControlling, @unchecked Sendable {
    var current = RickSettings()
    private(set) var written: [String] = []
    var links: [Connection] = []
    var failing: String?

    private var listeners: [AsyncStream<Void>.Continuation] = []

    func edit(_ change: (inout RickSettings) -> Void) { change(&current); changed() }
    private func changed() { for listener in listeners { listener.yield() } }
    func link(_ connection: Connection) { links.append(connection) }

    func settings() -> RickSettings { current }
    func settingChanges() -> AsyncStream<Void> {
        let (stream, listener) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        listeners.append(listener)
        return stream
    }
    func apply(_ spec: SettingSpec, _ value: SettingValue) throws {
        if let failing { throw ChatError.invalidRequest(failing) }
        current = try spec.write(value, into: current)
        written.append(spec.key)
        changed()
    }
    func providers() -> [ModelProviderInfo] {
        [ModelProviderInfo(name: "anthropic", configured: true, consented: true), ModelProviderInfo(name: "openai", configured: false, consented: false)]
    }
    nonisolated func canonical(_ field: ModelField, _ text: String) -> String? {
        let provider = String(text.prefix { $0 != ":" })
        return switch field {
        case .selection: ["apple", "pcc"].contains(text) || ["anthropic", "openai"].contains(provider) && text.count > provider.count + 1 ? text : nil
        case .effort: ["default", "off", "low", "medium", "high"].contains(text) ? text : nil
        case .provider: ["anthropic", "openai"].contains(text) ? text : nil
        }
    }
    func connections() -> [Connection] { links }
    func setConnection(_ kind: Connection.Kind, _ name: String, enabled: Bool) throws {
        guard let index = links.firstIndex(where: { $0.kind == kind && $0.name == name }) else { throw ChatError.invalidRequest("No such connection.") }
        links[index].enabled = enabled
    }
}

/// Approves every card, after running `before`, so a test can change the world between what the card showed and what is applied.
@MainActor private final class Meddling: ApprovalPresenter {
    var before: () async -> Void = {}
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { await before(); return .allowOnce }
    func gate(_ h: Harness) -> ToolGate { ToolGate(approver: Approver(settings: h.settings, presenter: self, sessionPass: .declined), trace: h.trace, undo: h.undo) }
}

@MainActor private struct Rig {
    let h: Harness
    let control = FakeControl()
    let log = SelfUndoLog(launch: "t")

    init(_ decisions: [ApprovalDecision] = [], journal: Bool = true) { h = Harness(decisions, journal: journal) }
    var settings: SettingsTool { SettingsTool(gate: h.gate, control: control, log: log) }
    var models: ModelsTool { ModelsTool(gate: h.gate, control: control, log: log) }
    var connections: ConnectionsTool { ConnectionsTool(gate: h.gate, control: control, log: log) }
    var asked: [ApprovalRequest] { h.presenter.asked }
    func set(_ key: String, _ value: String) async throws -> String { try await settings.call(arguments: .init(action: .set, key: key, value: value)) }
}

@MainActor
struct SettingsToolTests {
    @Test func searchAndGetShowCurrentValuesAndWhoMayChangeThem() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        let found = try await r.settings.call(arguments: .init(action: .search, key: "quiet hours"))
        #expect(found.contains("proactive.quiet_hours = off") && found.contains("proactive.quiet_start_minute = 1320"))
        let locked = try await r.settings.call(arguments: .init(action: .get, key: "app_control"))
        #expect(locked.contains("app_control = on") && locked.contains("[Settings only]"))
        #expect(try await r.settings.call(arguments: .init(action: .get, key: "model")).contains("[use models]"))
        #expect(try await r.settings.call(arguments: .init(action: .search, key: "zzzz")).contains("No setting matches"))
        #expect(r.asked.isEmpty)
    }

    @Test func aSafeChangeAppliesAtOnceWithoutACardAndUndoPutsItBack() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        let said = try await r.set("auto_open_on_answer", "on")
        #expect(said.contains("auto_open_on_answer: off -> on") && said.contains("[Undo with id s1-t]"))
        #expect(r.control.current.autoOpenOnAnswer)
        #expect(r.asked.isEmpty)
        #expect(try await r.settings.call(arguments: .init(action: .undo, id: "s1-t")).hasPrefix("Undone"))
        #expect(!r.control.current.autoOpenOnAnswer)
        #expect(try await r.settings.call(arguments: .init(action: .undo)).contains("nothing to undo"))
        #expect(r.control.written == ["auto_open_on_answer", "auto_open_on_answer"])
    }

    @Test func nestedKeysAndNumbersGoThroughTheSameRoute() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        _ = try await r.set("proactive.quiet_hours", "true")
        _ = try await r.set("fan_out_limit", "12")
        let now = r.control.current
        #expect(now.proactive.quietHours && now.fanOutLimit == 12)
        #expect(try await r.set("fan_out_limit", "12").contains("already 12"))
        #expect(r.control.written == ["proactive.quiet_hours", "fan_out_limit"])
    }

    @Test func undoWithoutAnIdTakesTheNewestAndAnIdTakesThatOne() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        _ = try await r.set("auto_open_on_answer", "on")
        _ = try await r.set("spoken_progress", "off")
        _ = try await r.set("speak_proactive", "off")
        _ = try await r.settings.call(arguments: .init(action: .undo, id: "s2-t"))
        #expect(r.control.current.spokenProgress && !r.control.current.speakProactive)
        _ = try await r.settings.call(arguments: .init(action: .undo))
        #expect(r.control.current.speakProactive && r.control.current.autoOpenOnAnswer)
        #expect(try await r.settings.call(arguments: .init(action: .undo, id: "s2-t")).contains("No change has the id s2-t"))
    }

    @Test func undoLeavesAValueAloneThatChangedAfterwards() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        _ = try await r.set("fan_out_limit", "12")
        r.control.edit { $0.fanOutLimit = 20 }
        #expect(try await r.settings.call(arguments: .init(action: .undo)).contains("changed since"))
        #expect(r.control.current.fanOutLimit == 20)
    }

    @Test func badInputIsRefusedBeforeAnythingChangesOrAsks() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        #expect(try await r.set("auto_open_on_answer", "maybe").contains("takes on or off"))
        #expect(try await r.set("fan_out_limit", "999").contains("from 1 to 32"))
        #expect(try await r.set("fan_out_limit", "fast").contains("whole number"))
        #expect(try await r.set("proactive.volume", "loud").contains("takes one of"))
        #expect(try await r.set("no_such_key", "1").contains("No setting is named"))
        #expect(try await r.settings.call(arguments: .init(action: .set, key: "fan_out_limit")).contains("Give value"))
        #expect(try await r.settings.call(arguments: .init(action: .set, value: "1")).contains("Give key"))
        #expect(r.asked.isEmpty && (r.control.written).isEmpty)
    }

    @Test func keysAndSecretsAreNeverReadOrWritten() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        for key in ["api_key", "anthropic_api_key", "openai_token", "mcp_secret", "keychain_password"] {
            #expect(try await r.set(key, "sk-123").contains("never available"), "\(key)")
            #expect(try await r.settings.call(arguments: .init(action: .get, key: key)).contains("never available"), "\(key)")
        }
        #expect(r.asked.isEmpty && (r.control.written).isEmpty)
    }

    @Test func safetyKeysAndToolOwnedKeysAreRefusedWithoutACard() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        for (key, value) in [("app_control", "off"), ("approval_mode", "auto"), ("always_allow", "shell.run"), ("cloud_consent", "openai"), ("sentinel_mode", "off"), ("scripts_may_answer_approvals", "on")] {
            #expect(try await r.set(key, value).contains("only the person can change it"), "\(key)")
        }
        #expect(try await r.set("model", "apple").contains("models tool"))
        #expect(try await r.set("disabled_skills", "x").contains("connections tool"))
        #expect(r.asked.isEmpty)
        let now = r.control.current
        #expect(now.appControl && now.approvalMode == .askOnce && now.alwaysAllow.isEmpty && now.cloudConsent.isEmpty)
    }

    @Test func aRiskyChangeShowsACardEveryTimeAndAppliesOnlyWhenAllowed() async throws {
        let r = Rig([.deny, .allowOnce]); defer { r.h.cleanUp() }
        #expect(try await r.set("custom_instructions", "Answer in French").contains("Declined"))
        #expect(r.control.current.customInstructions.isEmpty)
        #expect(try await r.set("custom_instructions", "Answer in French").contains("[Undo with id"))
        #expect(r.control.current.customInstructions == "Answer in French")
        #expect(r.asked.count == 2)
        #expect(r.asked.allSatisfy { $0.askEveryTime && $0.risk == .system && $0.key == "settings.set#system" && !$0.inWorkspace })
        #expect(r.asked[0].summary.contains("custom_instructions") && r.asked[0].summary.contains("Answer in French"))
    }

    @Test func turningOnAsksButTurningOffDoesNot() async throws {
        let r = Rig([.allowOnce]); defer { r.h.cleanUp() }
        _ = try await r.set("front_context", "on")
        #expect(r.asked.count == 1 && r.asked[0].askEveryTime)
        _ = try await r.set("front_context", "off")
        #expect(r.asked.count == 1)
        #expect(!r.control.current.frontContext)
    }

    @Test func dataDeletingRetentionAndSafetyLikeSwitchesAsk() async throws {
        let r = Rig([.allowOnce, .allowOnce]); defer { r.h.cleanUp() }
        for (key, value) in [("undo_retention_days", "3"), ("audit_retention_days", "10"), ("cancel_window", "off"), ("front_context", "off")] { _ = try await r.set(key, value) }
        #expect(r.asked.map(\.key) == ["settings.set#system", "settings.set#system", "settings.set#system"])
    }

    @Test func aTurnThatMayNotChangeAnythingRefusesTheWrite() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        let gate = ToolGate(approver: r.h.approver, trace: r.h.trace, readOnly: true, undo: r.h.undo)
        let tool = SettingsTool(gate: gate, control: r.control, log: r.log)
        #expect(try await tool.call(arguments: .init(action: .set, key: "auto_open_on_answer", value: "on")).contains("asked for no changes"))
        #expect((r.control.written).isEmpty)
        #expect(try await tool.call(arguments: .init(action: .get, key: "auto_open_on_answer")).contains("= off"))
    }

    @Test func aFailedWriteRecordsNothingToUndo() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        r.control.fail("That key is taken.")
        #expect(try await r.set("voice_key", "fn").contains("That key is taken."))
        #expect(try await r.settings.call(arguments: .init(action: .undo)).contains("nothing to undo"))
    }

    @Test func theUndoLogKeepsOnlyItsDepthAndPushAndPopCostTheSameWhenFull() async throws {
        let log = SelfUndoLog(depth: 3, launch: "t")
        let ids = (0..<5).map { n in log.push("change \(n)") {} }
        #expect(ids == ["s1-t", "s2-t", "s3-t", "s4-t", "s5-t"])
        await #expect(throws: ChatError.self) { try await log.undo("s1-t") }
        await #expect(throws: ChatError.self) { try await log.undo("s2-t") }
        #expect(try await log.undo("s3-t") == "Undone: change 2.")
        #expect(try await log.undo(nil) == "Undone: change 4.")
        #expect(try await log.undo(nil) == "Undone: change 3.")
        await #expect(throws: ChatError.self) { try await log.undo(nil) }
    }

    @Test func aRevertThatFailsLeavesTheChangeInTheLogToBeTriedAgain() async throws {
        let log = SelfUndoLog(launch: "t")
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let id = log.push("change") { if attempts.withLock({ $0 += 1; return $0 }) == 1 { throw ChatError.invalidRequest("busy") } }
        await #expect(throws: ChatError.self) { try await log.undo(id) }
        #expect(try await log.undo(nil) == "Undone: change.", "the entry was kept, and now the newest one is it")
        #expect(attempts.withLock { $0 } == 2)
        await #expect(throws: ChatError.self) { try await log.undo(id) }
        #expect(attempts.withLock { $0 } == 2, "a reverted change is gone")
    }

    @Test func idsDoNotRepeatAcrossLaunchesSoAStaleOneNamesNothing() async throws {
        let (before, after) = (SelfUndoLog(), SelfUndoLog())
        let reverted = OSAllocatedUnfairLock(initialState: 0)
        let old = before.push("old change") {}
        let new = after.push("new change") { reverted.withLock { $0 += 1 } }
        #expect(old != new && old.hasPrefix("s1-") && new.hasPrefix("s1-"))
        await #expect(throws: ChatError.self) { try await after.undo(old) }
        #expect(reverted.withLock { $0 } == 0, "an id from before the restart cannot undo this launch's change")
    }

    @Test func aSettingIsAppliedExactlyAsTheCardShowedItAndRefusedWhenItChangedMeanwhile() async throws {
        let h = Harness(journal: true); defer { h.cleanUp() }
        let control = FakeControl(), presenter = Meddling()
        let tool = SettingsTool(gate: presenter.gate(h), control: control, log: SelfUndoLog(launch: "t"))
        let applied = try await tool.call(arguments: .init(action: .set, key: "custom_instructions", value: "Answer in French"))
        #expect(applied.contains("custom_instructions: (empty) -> Answer in French") && control.current.customInstructions == "Answer in French")
        presenter.before = { control.edit { $0.customInstructions = "Answer in German" } }
        let refused = try await tool.call(arguments: .init(action: .set, key: "custom_instructions", value: "Answer in Dutch"))
        #expect(refused.contains("changed after the change was planned") && control.current.customInstructions == "Answer in German")
        #expect(control.written == ["custom_instructions"], "the refused change wrote nothing")
    }

    @Test func aModelChangeIsAppliedAsShownAndRefusedWhenTheModelMovedMeanwhile() async throws {
        let h = Harness(journal: true); defer { h.cleanUp() }
        let control = FakeControl(), presenter = Meddling()
        let tool = ModelsTool(gate: presenter.gate(h), control: control, log: SelfUndoLog(launch: "t"))
        presenter.before = { control.edit { $0.model = "pcc" } }
        let refused = try await tool.call(arguments: .init(action: .set, entry: "anthropic:claude-sonnet-5-5"))
        #expect(refused.contains("changed after the change was planned") && control.current.model == "pcc")
        presenter.before = {}
        #expect(try await tool.call(arguments: .init(action: .set, entry: "anthropic:claude-sonnet-5-5")).contains("model: pcc -> anthropic:claude-sonnet-5-5"))
    }

    @Test func aConnectionSwitchIsAppliedAsShownAndRefusedWhenItFlippedMeanwhile() async throws {
        let h = Harness(journal: true); defer { h.cleanUp() }
        let control = FakeControl(), presenter = Meddling()
        control.link(Connection(kind: .mcp, name: "github", enabled: false))
        let tool = ConnectionsTool(gate: presenter.gate(h), control: control, log: SelfUndoLog(launch: "t"))
        presenter.before = { control.links[0].enabled = true }
        #expect(try await tool.call(arguments: .init(action: .enable, name: "github")).contains("changed after the change was planned"))
        #expect(control.links[0].enabled, "nothing was switched by the refused call")
        control.links[0].enabled = false
        presenter.before = {}
        #expect(try await tool.call(arguments: .init(action: .enable, name: "github")).contains("mcp github: off -> on") && control.links[0].enabled)
    }

    @Test func aSettingNeverShowsAUrlsCredentialsOrQueryToTheModel() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        r.control.edit { $0.cloudBaseURLs = ["openai": "https://me:hunter2@proxy.example.com/v1?api_key=sk-secret"] }
        for action in [SettingsAction.get, .search] {
            let said = try await r.settings.call(arguments: .init(action: action, key: action == .get ? "cloud_base_urls" : "server address"))
            #expect(said.contains("https://…@proxy.example.com/v1?…") && !said.contains("hunter2") && !said.contains("sk-secret"), "\(action)")
        }
    }

    @Test func manyPushesAndUndosAtOnceGiveEveryChangeItsOwnIdAndRevertEachOnce() async {
        let log = SelfUndoLog(depth: 64, launch: "t")
        let reverted = OSAllocatedUnfairLock(initialState: [String: Int]())
        let ids = await withTaskGroup(of: String.self) { group -> [String] in
            for n in 0..<64 { group.addTask { log.push("c\(n)") { reverted.withLock { $0["c\(n)", default: 0] += 1 } } } }
            var ids: [String] = []
            for await id in group { ids.append(id) }
            return ids
        }
        #expect(Set(ids).count == 64)
        await withTaskGroup(of: Void.self) { group in
            for id in ids + ids { group.addTask { _ = try? await log.undo(id) } }
        }
        #expect(reverted.withLock { $0.count == 64 && $0.values.allSatisfy { $0 == 1 } })
    }

    @Test func aWatchATaskOrAnOutsideCallerGetsNoSelfControlTools() {
        let h = Harness(journal: true); defer { h.cleanUp() }
        var system = h.system
        system.selfControl = FakeControl()
        func names(_ caller: String) -> Set<String> { Set(RickTools.selfControl(system, approver: h.approver, trace: h.trace, caller: caller).map(\.name)) }
        for caller in ["watch", "task", "external", "someone-else"] { #expect(names(caller).isEmpty, "\(caller)") }
        for caller in ["chat", "cli"] { #expect(names(caller) == ["settings", "models", "connections"], "\(caller)") }
        system.memory = MemoryStore(directory: h.root.appending(path: "memory"), embedder: nil)
        #expect(Set(RickTools.selfControl(system, approver: h.approver, trace: h.trace).map(\.name)) == ["settings", "models", "connections", "memory_edit"])
        #expect(RickTools.selfControl(system, approver: h.approver, trace: h.trace, caller: "watch").isEmpty)
        system.selfControl = nil
        #expect(Set(RickTools.selfControl(system, approver: h.approver, trace: h.trace).map(\.name)) == ["memory_edit"])
        system.memory = nil
        #expect(RickTools.selfControl(system, approver: h.approver, trace: h.trace).isEmpty)
    }

    @Test func theToolsNameTheirKeywordsSoFindToolsReachesThem() {
        let h = Harness()
        defer { h.cleanUp() }
        var system = h.system
        system.selfControl = FakeControl()
        system.memory = MemoryStore(directory: h.root.appending(path: "memory"), embedder: nil)
        let tools = RickTools.selfControl(system, approver: h.approver, trace: h.trace)
        let catalog = CapabilityCatalog(tools: tools, skills: [], servers: [:], snapshot: nil)
        for (words, tool) in [("turn off spoken progress", "settings"), ("Switch model to claude", "models"), ("what are my settings", "settings"), ("list my memories", "memory_edit")] {
            #expect(catalog.search(words, kinds: [.tool]).matches.first?.name == tool, "\(words)")
        }
        #expect(catalog.search("what is the weather in Paris", kinds: [.tool]).total == 0)
        #expect(TurnIntent.selfControlTools == ["settings", "models", "connections", "memory_edit"])
    }
}

private extension FakeControl {
    func fail(_ reason: String?) { failing = reason }
}

@MainActor
struct ModelsToolTests {
    @Test func showNamesTheSelectedModelAndProvidersWithoutAnyKey() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        #expect(try await r.models.call(arguments: .init(action: .show)).contains("Selected model: none"))
        r.control.edit { $0.model = "anthropic:claude-sonnet-5-5"; $0.reasoningEffort = ["anthropic": "low"] }
        let shown = try await r.models.call(arguments: .init(action: .show))
        #expect(shown.contains("Selected model: anthropic:claude-sonnet-5-5"))
        #expect(shown.contains("anthropic: set up, allowed, effort low") && shown.contains("openai: not set up, not allowed"))
        #expect(!shown.lowercased().contains("sk-") && r.asked.isEmpty)
    }

    @Test func changingTheModelShowsACardThenAppliesAndUndoRestoresIt() async throws {
        let r = Rig([.allowOnce, .allowOnce]); defer { r.h.cleanUp() }
        let set = try await r.models.call(arguments: .init(action: .set, entry: "anthropic:claude-sonnet-5-5"))
        #expect(set.contains("model: ") && set.contains("-> anthropic:claude-sonnet-5-5") && set.contains("[Undo with id s1-t]"))
        _ = try await r.models.call(arguments: .init(action: .set, entry: "pcc"))
        #expect(r.control.current.model == "pcc")
        #expect(r.asked.count == 2 && r.asked.allSatisfy { $0.risk == .system && $0.askEveryTime })
        _ = try await r.models.call(arguments: .init(action: .undo))
        #expect(r.control.current.model == "anthropic:claude-sonnet-5-5")
        r.control.edit { $0.model = "pcc" }
        #expect(try await r.models.call(arguments: .init(action: .undo, id: "s1-t")).contains("changed since"))
        #expect(r.control.current.model == "pcc")
    }

    @Test func aDeniedModelChangeLeavesTheModelAlone() async throws {
        let r = Rig([.deny]); defer { r.h.cleanUp() }
        #expect(try await r.models.call(arguments: .init(action: .set, entry: "openai:gpt-5")).contains("Declined"))
        #expect(r.control.current.model == nil)
    }

    @Test func aBadModelIsRefusedBeforeAsking() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        #expect(try await r.models.call(arguments: .init(action: .set, entry: "gpt-9000")).contains("Use apple, pcc, or a provider name with its model"))
        #expect(try await r.models.call(arguments: .init(action: .set, entry: "openai")).contains("Use apple, pcc, or a provider name with its model"))
        #expect(try await r.models.call(arguments: .init(action: .set)).contains("Give entry"))
        #expect(r.asked.isEmpty && (r.control.written).isEmpty)
    }

    @Test func aModelWhoseProviderCannotAnswerIsFlaggedInTheReply() async throws {
        let r = Rig([.allowOnce]); defer { r.h.cleanUp() }
        let said = try await r.models.call(arguments: .init(action: .set, entry: "openai:gpt-5"))
        #expect(said.contains("openai is not set up"))
    }

    @Test func thinkingEffortDoesNotAsk() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        let effort = try await r.models.call(arguments: .init(action: .effort, provider: "anthropic", value: "high"))
        #expect(effort.contains("[Undo with id s1-t]") && r.asked.isEmpty)
        #expect(r.control.current.reasoningEffort == ["anthropic": "high"])
        _ = try await r.models.call(arguments: .init(action: .effort, provider: "anthropic", value: "default"))
        #expect(r.control.current.reasoningEffort.isEmpty)
    }

    @Test func unknownProvidersAndLevelsAreRefused() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        #expect(try await r.models.call(arguments: .init(action: .effort, provider: "acme", value: "low")).contains("provider name from show"))
        #expect(try await r.models.call(arguments: .init(action: .effort, provider: "anthropic", value: "extreme")).contains("Use default, off, low"))
        #expect(try await r.models.call(arguments: .init(action: .effort, provider: "anthropic")).contains("Give value"))
        #expect(r.asked.isEmpty && (r.control.written).isEmpty)
    }
}

@MainActor
struct ConnectionsToolTests {
    private func rig(_ decisions: [ApprovalDecision] = []) -> Rig {
        let r = Rig(decisions)
        for link in [Connection(kind: .mcp, name: "github", enabled: true, detail: "http"), Connection(kind: .skill, name: "github", enabled: false), Connection(kind: .source, name: "mail", enabled: false),
                     Connection(kind: .app, name: "com.apple.Notes/create-note", enabled: true, detail: "Notes")] { r.control.link(link) }
        return r
    }

    @Test func listShowsEveryKindAndFiltersByKind() async throws {
        let r = rig(); defer { r.h.cleanUp() }
        let all = try await r.connections.call(arguments: .init(action: .list))
        #expect(all.contains("mcp | github | on | http") && all.contains("skill | github | off") && all.contains("app | com.apple.Notes/create-note | on | Notes"))
        let only = try await r.connections.call(arguments: .init(action: .list, kind: "source"))
        #expect(only.hasPrefix("source | mail | off") && !only.contains("mcp |"))
        #expect(try await r.connections.call(arguments: .init(action: .list, kind: "bogus")).contains("kind is one of"))
        #expect(r.asked.isEmpty)
    }

    @Test func switchingOneOffAppliesAtOnceAndUndoSwitchesItBackOnWithoutACard() async throws {
        let r = rig(); defer { r.h.cleanUp() }
        let said = try await r.connections.call(arguments: .init(action: .disable, kind: "mcp", name: "github"))
        #expect(said.contains("mcp github: on -> off") && said.contains("[Undo with id s1-t]") && r.asked.isEmpty)
        #expect(r.control.links.first { $0.kind == .mcp }?.enabled == false)
        _ = try await r.connections.call(arguments: .init(action: .undo))
        #expect(r.control.links.first { $0.kind == .mcp }?.enabled == true && r.asked.isEmpty)
    }

    @Test func switchingOneOnAsksEveryTime() async throws {
        let r = rig([.deny, .allowOnce]); defer { r.h.cleanUp() }
        #expect(try await r.connections.call(arguments: .init(action: .enable, name: "mail")).contains("Declined"))
        #expect(r.control.links.first { $0.name == "mail" }?.enabled == false)
        _ = try await r.connections.call(arguments: .init(action: .enable, name: "mail"))
        #expect(r.control.links.first { $0.name == "mail" }?.enabled == true)
        #expect(r.asked.count == 2 && r.asked.allSatisfy { $0.askEveryTime && $0.risk == .system })
    }

    @Test func aNameTwoKindsShareNeedsAKindAndAnUnknownOneIsRefused() async throws {
        let r = rig(); defer { r.h.cleanUp() }
        #expect(try await r.connections.call(arguments: .init(action: .disable, name: "github")).contains("both have github"))
        #expect(try await r.connections.call(arguments: .init(action: .disable, name: "nothing")).contains("Nothing is named"))
        #expect(try await r.connections.call(arguments: .init(action: .disable)).contains("Give name"))
        #expect(try await r.connections.call(arguments: .init(action: .disable, kind: "mcp", name: "github")).contains("off"))
        #expect(try await r.connections.call(arguments: .init(action: .disable, kind: "mcp", name: "github")).contains("already off"))
    }

    @Test func appCommandsSwitchByBundleAndCommand() async throws {
        let r = rig(); defer { r.h.cleanUp() }
        _ = try await r.connections.call(arguments: .init(action: .disable, name: "com.apple.Notes/create-note"))
        #expect(r.control.links.first { $0.kind == .app }?.enabled == false)
    }
}
