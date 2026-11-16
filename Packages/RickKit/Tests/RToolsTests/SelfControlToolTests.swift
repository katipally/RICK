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
        [ModelProviderInfo(name: "anthropic", configured: true, consented: true, model: "claude-sonnet-5-5"), ModelProviderInfo(name: "openai", configured: false, consented: false, model: "gpt-5")]
    }
    nonisolated func canonical(_ field: ModelField, _ text: String) -> String? {
        let provider = String(text.prefix { $0 != ":" })
        return switch field {
        case .chainEntry: ["local", "pcc", "auto"].contains(text) || ["anthropic", "openai"].contains(provider) ? text : nil
        case .auxSlot: ["fast", "vision", "voice"].contains(text) ? text : nil
        case .auxChoice: ["same", "local", "pcc"].contains(text) || ["anthropic", "openai"].contains(provider) ? text : nil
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
        #expect(try await r.settings.call(arguments: .init(action: .get, key: "model_chain")).contains("[use models]"))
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
        _ = try await r.set("endpoint_ms", "1200")
        let now = r.control.current
        #expect(now.proactive.quietHours && now.endpointMs == 1_200)
        #expect(try await r.set("endpoint_ms", "1200").contains("already 1200"))
        #expect(r.control.written == ["proactive.quiet_hours", "endpoint_ms"])
    }

    @Test func undoWithoutAnIdTakesTheNewestAndAnIdTakesThatOne() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        _ = try await r.set("auto_open_on_answer", "on")
        _ = try await r.set("spoken_progress", "off")
        _ = try await r.set("cursor_companion", "off")
        _ = try await r.settings.call(arguments: .init(action: .undo, id: "s2-t"))
        #expect(r.control.current.spokenProgress && !r.control.current.cursorCompanion)
        _ = try await r.settings.call(arguments: .init(action: .undo))
        #expect(r.control.current.cursorCompanion && r.control.current.autoOpenOnAnswer)
        #expect(try await r.settings.call(arguments: .init(action: .undo, id: "s2-t")).contains("No change has the id s2-t"))
    }

    @Test func undoLeavesAValueAloneThatChangedAfterwards() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        _ = try await r.set("endpoint_ms", "1200")
        r.control.edit { $0.endpointMs = 700 }
        #expect(try await r.settings.call(arguments: .init(action: .undo)).contains("changed since"))
        #expect(r.control.current.endpointMs == 700)
    }

    @Test func badInputIsRefusedBeforeAnythingChangesOrAsks() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        #expect(try await r.set("auto_open_on_answer", "maybe").contains("takes on or off"))
        #expect(try await r.set("endpoint_ms", "99999").contains("from 500 to 2000"))
        #expect(try await r.set("endpoint_ms", "fast").contains("whole number"))
        #expect(try await r.set("proactive.volume", "loud").contains("takes one of"))
        #expect(try await r.set("no_such_key", "1").contains("No setting is named"))
        #expect(try await r.settings.call(arguments: .init(action: .set, key: "endpoint_ms")).contains("Give value"))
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
        for (key, value) in [("app_control", "off"), ("approval_mode", "auto"), ("always_allow", "shell.run"), ("cloud_consent", "openai"), ("sentinel_mode", "off"), ("sensitive_apps", "x"), ("scripts_may_answer_approvals", "on")] {
            #expect(try await r.set(key, value).contains("only the person can change it"), "\(key)")
        }
        #expect(try await r.set("model_chain", "local").contains("models tool"))
        #expect(try await r.set("disabled_skills", "x").contains("connections tool"))
        #expect(r.asked.isEmpty)
        let now = r.control.current
        #expect(now.appControl && now.approvalMode == .auto && now.alwaysAllow.isEmpty && now.cloudConsent.isEmpty)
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
        _ = try await r.set("meetings_enabled", "on")
        #expect(r.asked.count == 1 && r.asked[0].askEveryTime)
        _ = try await r.set("meetings_enabled", "off")
        #expect(r.asked.count == 1)
        #expect(!r.control.current.meetingsEnabled)
    }

    @Test func dataDeletingRetentionAndSafetyLikeSwitchesAsk() async throws {
        let r = Rig([.allowOnce, .allowOnce, .allowOnce, .allowOnce]); defer { r.h.cleanUp() }
        for (key, value) in [("meetings_retention_days", "3"), ("audit_retention_days", "10"), ("cancel_window", "off"), ("front_context", "off")] { _ = try await r.set(key, value) }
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

    @Test func aModelChainEditIsAppliedAsShownAndRefusedWhenTheChainMovedMeanwhile() async throws {
        let h = Harness(journal: true); defer { h.cleanUp() }
        let control = FakeControl(), presenter = Meddling()
        let tool = ModelsTool(gate: presenter.gate(h), control: control, log: SelfUndoLog(launch: "t"))
        presenter.before = { control.edit { $0.modelChain = ["pcc"] } }
        let refused = try await tool.call(arguments: .init(action: .add, entry: "anthropic"))
        #expect(refused.contains("changed after the change was planned") && control.current.modelChain == ["pcc"])
        presenter.before = {}
        #expect(try await tool.call(arguments: .init(action: .add, entry: "anthropic")).contains("model_chain: pcc -> pcc, anthropic"))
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

    @Test func aRoutineATaskOrAnOutsideCallerGetsNoSelfControlTools() {
        let h = Harness(journal: true); defer { h.cleanUp() }
        var system = h.system
        system.selfControl = FakeControl()
        system.meetingAdmin = FakeMeetings()
        func names(_ caller: String) -> Set<String> { Set(RickTools.selfControl(system, approver: h.approver, trace: h.trace, caller: caller).map(\.name)) }
        for caller in ["routine", "task", "external", "someone-else"] { #expect(names(caller).isEmpty, "\(caller)") }
        for caller in ["chat", "cli"] { #expect(names(caller) == ["settings", "models", "connections", "meetings"], "\(caller)") }
        system.meetingAdmin = nil
        #expect(Set(RickTools.selfControl(system, approver: h.approver, trace: h.trace).map(\.name)) == ["settings", "models", "connections"])
        system.memory = MemoryStore(directory: h.root.appending(path: "memory"), embedder: nil)
        #expect(Set(RickTools.selfControl(system, approver: h.approver, trace: h.trace).map(\.name)) == ["settings", "models", "connections", "memory_edit"])
        #expect(RickTools.selfControl(system, approver: h.approver, trace: h.trace, caller: "routine").isEmpty)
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
        for (words, tool) in [("turn off the cursor companion", "settings"), ("turn off spoken progress", "settings"), ("Switch model to claude", "models"), ("what are my settings", "settings"), ("list my memories", "memory_edit")] {
            #expect(catalog.search(words, kinds: [.tool]).matches.first?.name == tool, "\(words)")
        }
        #expect(catalog.search("what is the weather in Paris", kinds: [.tool]).total == 0)
        #expect(TurnIntent.selfControlTools == ["settings", "models", "connections", "meetings", "memory_edit"])
    }
}

private extension FakeControl {
    func fail(_ reason: String?) { failing = reason }
}

@MainActor
struct ModelsToolTests {
    @Test func showListsTheChainSlotsAndProvidersWithoutAnyKey() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        r.control.edit { $0.modelChain = ["anthropic:claude-sonnet-5-5", "local"]; $0.auxModels = ["fast": "local"]; $0.reasoningEffort = ["anthropic": "low"] }
        let shown = try await r.models.call(arguments: .init(action: .show))
        #expect(shown.contains("1 anthropic:claude-sonnet-5-5") && shown.contains("2 local") && shown.contains("fast=local"))
        #expect(shown.contains("anthropic: set up, allowed, model claude-sonnet-5-5, effort low") && shown.contains("openai: not set up, not allowed"))
        #expect(!shown.lowercased().contains("sk-") && r.asked.isEmpty)
    }

    @Test func changingTheChainShowsACardThenAppliesAndUndoRestoresIt() async throws {
        let r = Rig([.allowOnce, .allowOnce, .allowOnce, .allowOnce]); defer { r.h.cleanUp() }
        var added = try await r.models.call(arguments: .init(action: .add, entry: "anthropic:claude-sonnet-5-5", position: 1))
        #expect(added.contains("model_chain: local -> anthropic:claude-sonnet-5-5, local") && added.contains("[Undo with id s1-t]"))
        _ = try await r.models.call(arguments: .init(action: .add, entry: "pcc"))
        _ = try await r.models.call(arguments: .init(action: .move, position: 3, to: 1))
        #expect(r.control.current.modelChain == ["pcc", "anthropic:claude-sonnet-5-5", "local"])
        added = try await r.models.call(arguments: .init(action: .set, entry: "auto", position: 2))
        #expect(r.control.current.modelChain == ["pcc", "auto", "local"])
        #expect(r.asked.count == 4 && r.asked.allSatisfy { $0.risk == .system && $0.askEveryTime })
        _ = try await r.models.call(arguments: .init(action: .undo))
        #expect(r.control.current.modelChain == ["pcc", "anthropic:claude-sonnet-5-5", "local"])
        #expect(try await r.models.call(arguments: .init(action: .undo, id: "s1-t")).contains("changed since"))
        #expect(r.control.current.modelChain == ["pcc", "anthropic:claude-sonnet-5-5", "local"])
    }

    @Test func aDeniedChainChangeLeavesTheChainAlone() async throws {
        let r = Rig([.deny]); defer { r.h.cleanUp() }
        #expect(try await r.models.call(arguments: .init(action: .add, entry: "openai:gpt-5")).contains("Declined"))
        #expect(r.control.current.modelChain == ["local"])
    }

    @Test func badChainEditsAreRefusedBeforeAsking() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        #expect(try await r.models.call(arguments: .init(action: .add, entry: "gpt-9000")).contains("Use local, pcc, auto"))
        #expect(try await r.models.call(arguments: .init(action: .add, entry: "local")).contains("already in the chain"))
        #expect(try await r.models.call(arguments: .init(action: .remove, position: 1)).contains("at least one hop"))
        #expect(try await r.models.call(arguments: .init(action: .remove, position: 5)).contains("hop number from 1 to 1"))
        #expect(try await r.models.call(arguments: .init(action: .move, position: 1)).contains("to is a hop number"))
        #expect(r.asked.isEmpty && (r.control.written).isEmpty)
    }

    @Test func aHopThatCannotRunIsFlaggedInTheReply() async throws {
        let r = Rig([.allowOnce]); defer { r.h.cleanUp() }
        let said = try await r.models.call(arguments: .init(action: .add, entry: "openai"))
        #expect(said.contains("openai is not set up"))
    }

    @Test func sideJobSlotsAndProviderModelsAskAndThinkingEffortDoesNot() async throws {
        let r = Rig([.allowOnce, .allowOnce]); defer { r.h.cleanUp() }
        _ = try await r.models.call(arguments: .init(action: .aux, value: "local", slot: "vision"))
        _ = try await r.models.call(arguments: .init(action: .model, provider: "anthropic", value: "claude-opus-5"))
        #expect(r.asked.count == 2)
        let effort = try await r.models.call(arguments: .init(action: .effort, provider: "anthropic", value: "high"))
        #expect(effort.contains("[Undo with id s3-t]") && r.asked.count == 2)
        let now = r.control.current
        #expect(now.auxModels == ["vision": "local"] && now.cloudModels == ["anthropic": "claude-opus-5"] && now.reasoningEffort == ["anthropic": "high"])
        _ = try await r.models.call(arguments: .init(action: .aux, value: "same", slot: "vision"))
        _ = try await r.models.call(arguments: .init(action: .effort, provider: "anthropic", value: "default"))
        #expect(r.control.current.auxModels.isEmpty && r.control.current.reasoningEffort.isEmpty)
    }

    @Test func unknownSlotsProvidersAndLevelsAreRefused() async throws {
        let r = Rig(); defer { r.h.cleanUp() }
        #expect(try await r.models.call(arguments: .init(action: .aux, value: "local", slot: "dreams")).contains("fast, vision or voice"))
        #expect(try await r.models.call(arguments: .init(action: .aux, value: "nowhere", slot: "fast")).contains("Use same, local, pcc"))
        #expect(try await r.models.call(arguments: .init(action: .model, provider: "acme", value: "x")).contains("provider name from show"))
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

actor FakeMeetings: MeetingManaging {
    private var meetings: [String: MeetingDetail]
    private(set) var deleted: [String] = []

    init() {
        let now = testNow()
        func item(_ id: Int64, _ text: String, _ status: MeetingActionItem.Status = .open) -> MeetingActionItem { MeetingActionItem(id: id, text: text, owner: .me, due: nil, status: status, reminderID: nil) }
        meetings = [
            "m1": MeetingDetail(id: "m1", title: "Standup", started: now, ended: nil, state: .done, summary: "Sync", note: nil, lines: [], actionItems: [item(1, "Send the deck"), item(2, "Book the room", .dismissed), item(3, "Email Sam", .reminderAdded)]),
            "m2": MeetingDetail(id: "m2", title: "Planning", started: now.addingTimeInterval(-86_400), ended: nil, state: .done, summary: nil, note: nil, lines: [], actionItems: [item(4, "Draft the plan")])
        ]
    }

    func search(_ query: String, from: Date?, to: Date?, limit: Int) -> [MeetingHit] {
        meetings.values.sorted { $0.started > $1.started }.prefix(limit).map { MeetingHit(id: $0.id, title: $0.title, started: $0.started, ended: nil, summary: $0.summary, lines: []) }
    }
    func meeting(id: String) -> MeetingDetail? { meetings[id] }
    func setActionItem(id: Int64, status: MeetingActionItem.Status) {
        for (key, meeting) in meetings {
            let items = meeting.actionItems.map { $0.id == id ? MeetingActionItem(id: $0.id, text: $0.text, owner: $0.owner, due: $0.due, status: status, reminderID: $0.reminderID) : $0 }
            meetings[key] = MeetingDetail(id: meeting.id, title: meeting.title, started: meeting.started, ended: meeting.ended, state: meeting.state, summary: meeting.summary, note: meeting.note, lines: meeting.lines, actionItems: items)
        }
    }
    func delete(id: String) { meetings[id] = nil; deleted.append(id) }
}

@MainActor
struct MeetingsToolTests {
    private func tool(_ h: Harness, _ store: FakeMeetings, _ log: SelfUndoLog = SelfUndoLog(launch: "t")) -> MeetingsTool { MeetingsTool(gate: h.gate, meetings: store, log: log, calendar: testCalendar()) }

    @Test func listAndItemsShowOpenWorkAcrossRecentMeetings() async throws {
        let h = Harness(journal: true); defer { h.cleanUp() }
        let t = tool(h, FakeMeetings())
        let list = try await t.call(arguments: .init(action: .list))
        #expect(list.contains("m1 |") && list.contains("Standup") && list.contains("m2 |") && list.hasPrefix("The text below came from"))
        let open = try await t.call(arguments: .init(action: .items))
        #expect(open.contains("item 1 | open | Send the deck") && open.contains("item 4 | open | Draft the plan") && !open.contains("Book the room") && !open.contains("Email Sam"))
        let one = try await t.call(arguments: .init(action: .items, meeting: "m1"))
        #expect(one.contains("item 2 | done | Book the room") && one.contains("item 3 | reminder added | Email Sam"))
        #expect(try await t.call(arguments: .init(action: .items, meeting: "nope")).contains("No meeting has the id nope"))
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func markingAnItemDoneAppliesAtOnceAndUndoReopensIt() async throws {
        let h = Harness(journal: true); defer { h.cleanUp() }
        let store = FakeMeetings(), t = tool(h, store)
        let said = try await t.call(arguments: .init(action: .done, meeting: "m1", item: 1))
        #expect(said.contains("action item 1: open -> done") && said.contains("[Undo with id s1-t]") && h.presenter.asked.isEmpty)
        #expect(await store.meeting(id: "m1")?.actionItems.first?.status == .dismissed)
        _ = try await t.call(arguments: .init(action: .undo))
        #expect(await store.meeting(id: "m1")?.actionItems.first?.status == .open)
    }

    @Test func markingDoneAppliesTheItemTheCardShowedAndIsRefusedWhenSomeoneElseGotThereFirst() async throws {
        let h = Harness(journal: false); defer { h.cleanUp() }
        let store = FakeMeetings(), presenter = Meddling()
        let t = MeetingsTool(gate: presenter.gate(h), meetings: store, log: SelfUndoLog(launch: "t"), calendar: testCalendar())
        presenter.before = { await store.setActionItem(id: 1, status: .dismissed) }
        #expect(try await t.call(arguments: .init(action: .done, meeting: "m1", item: 1)).contains("changed after the change was planned"))
        await store.setActionItem(id: 1, status: .open)
        presenter.before = {}
        #expect(try await t.call(arguments: .init(action: .done, meeting: "m1", item: 1)).contains("action item 1: open -> done"))
        #expect(try await t.call(arguments: .init(action: .done, meeting: "m1", item: 1)).contains("already done"), "an item that is not open shows no card")
    }

    @Test func anItemThatIsNotOpenOrNotThereIsLeftAlone() async throws {
        let h = Harness(journal: true); defer { h.cleanUp() }
        let t = tool(h, FakeMeetings())
        #expect(try await t.call(arguments: .init(action: .done, meeting: "m1", item: 2)).contains("already done"))
        #expect(try await t.call(arguments: .init(action: .done, meeting: "m1", item: 3)).contains("in Reminders"))
        #expect(try await t.call(arguments: .init(action: .done, meeting: "m1", item: 99)).contains("Give item"))
        #expect(try await t.call(arguments: .init(action: .done, meeting: "m1")).contains("Give item"))
    }

    @Test func deletingAMeetingAsksEveryTimeAsDestructiveAndOnlyActsWhenAllowed() async throws {
        let h = Harness([.deny, .allowOnce], journal: true); defer { h.cleanUp() }
        let store = FakeMeetings(), t = tool(h, store)
        #expect(try await t.call(arguments: .init(action: .delete, meeting: "m1")).contains("Declined"))
        #expect(await store.deleted.isEmpty)
        #expect(try await t.call(arguments: .init(action: .delete, meeting: "m1")).contains("Deleted the meeting"))
        #expect(await store.deleted == ["m1"])
        #expect(h.presenter.asked.count == 2 && h.presenter.asked.allSatisfy { $0.risk == .destructive && $0.askEveryTime && $0.summary.contains("cannot be undone") })
        #expect(try await t.call(arguments: .init(action: .delete, meeting: "m1")).contains("No meeting has the id m1"))
    }
}
