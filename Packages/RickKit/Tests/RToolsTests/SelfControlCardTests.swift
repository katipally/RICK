import Foundation
import os
import FoundationModels
import Testing
@testable import RChat
import RHome
@testable import RTools
@testable import RToolsCore

@MainActor
struct SelfControlCardTests {
    private func cards(_ h: Harness) -> [WidgetTree] {
        h.log.all.compactMap { if case .child(.widget(_, let tree, _)) = $0 { tree } else { nil } }
    }

    private func settings(_ h: Harness, _ control: FakeControl, _ log: SelfUndoLog) -> SettingsTool { SettingsTool(gate: h.gate, control: control, log: log) }

    /// A tap on a card, run the way the app runs it: the same tools, a fresh trace and gate.
    private func tap(_ h: Harness, _ control: FakeControl, _ log: SelfUndoLog, _ action: WidgetAction) async -> CardActions.Result {
        let approver = h.approver
        return await CardActions { trace in [SettingsTool(gate: ToolGate(approver: approver, trace: trace), control: control, log: log)] }.run(action, origin: .cardTap)
    }

    private func undoAction(_ tree: WidgetTree) throws -> WidgetAction {
        try #require(tree.nodes.first { $0.action == "undo" }?.run)
    }

    @Test func aChangeShowsANoticeWhoseUndoTargetsTheSameToolAndPutsItBack() async throws {
        let h = Harness(); defer { h.cleanUp() }
        let (control, log) = (FakeControl(), SelfUndoLog(launch: "t"))
        let said = try await settings(h, control, log).call(arguments: .init(action: .set, key: "auto_open_on_answer", value: "on"))
        #expect(said.contains("card with this result is shown"))
        let card = try #require(cards(h).first)
        #expect(card.root.text == "auto_open_on_answer: off -> on" && card.isCompact)
        let undo = try undoAction(card)
        #expect(undo == WidgetAction(tool: "settings", args: ["action": "undo", "id": "s1-t"]))
        let result = await tap(h, control, log, undo)
        #expect(result.step.status == .done && !control.current.autoOpenOnAnswer)
    }

    @Test func aChangeThatIsAlreadyInPlaceShowsNoCard() async throws {
        let h = Harness(); defer { h.cleanUp() }
        _ = try await settings(h, FakeControl(), SelfUndoLog(launch: "t")).call(arguments: .init(action: .set, key: "auto_open_on_answer", value: "off"))
        #expect(cards(h).isEmpty)
    }

    @Test func getShowsARowWhoseControlMatchesTheKindOfTheSetting() async throws {
        let h = Harness(); defer { h.cleanUp() }
        let tool = settings(h, FakeControl(), SelfUndoLog(launch: "t"))
        for key in ["auto_open_on_answer", "fan_out_limit", "proactive.volume"] { _ = try await tool.call(arguments: .init(action: .get, key: key)) }
        #expect(cards(h).count == 3)
        let rows = cards(h).map { $0.nodes.first { $0.run != nil } }
        let toggle = try #require(rows[0]), stepper = try #require(rows[1]), pick = try #require(rows[2])
        #expect(toggle.type == .button && toggle.mode == .toggle && toggle.value == 0)
        #expect(stepper.type == .slider && stepper.mode == .stepper && stepper.min == 1 && stepper.max == 32 && stepper.value == Double(RickSettings().fanOutLimit))
        #expect(pick.type == .choice && pick.mode == .segments && pick.items?.map(\.title) == ["off", "low", "normal", "high"])
        #expect([toggle, stepper, pick].allSatisfy { $0.run == WidgetAction(tool: "settings", args: ["action": "set", "key": .text($0.name ?? "auto_open_on_answer"), "value": "$value"]) || $0.type == .button })
        #expect(cards(h).allSatisfy { $0.isCompact })
    }

    @Test func getShowsNoRowForAKeyThePersonAloneMayChangeOrOneWithNoControl() async throws {
        let h = Harness(); defer { h.cleanUp() }
        let tool = settings(h, FakeControl(), SelfUndoLog(launch: "t"))
        for key in ["app_control", "model", "custom_instructions", "voice_dictionary"] { _ = try await tool.call(arguments: .init(action: .get, key: key)) }
        #expect(cards(h).isEmpty)
    }

    @Test func tappingAToggleAStepperAndAPickEachChangeTheSettingThroughTheGate() async throws {
        let h = Harness(); defer { h.cleanUp() }
        let (control, log) = (FakeControl(), SelfUndoLog(launch: "t"))
        let tool = settings(h, control, log)
        for key in ["auto_open_on_answer", "fan_out_limit", "proactive.volume"] { _ = try await tool.call(arguments: .init(action: .get, key: key)) }
        try #require(cards(h).count == 3)
        let rows = cards(h).map { WidgetCard(id: "w", tree: $0, fallback: "") }
        let flipped = await tap(h, control, log, try #require(rows[0].run("auto_open_on_answer", value: "1")).action)
        let nudged = await tap(h, control, log, try #require(rows[1].run("fan_out_limit", value: "12")).action)
        let picked = await tap(h, control, log, try #require(rows[2].run("proactive.volume", value: "low")).action)
        #expect([flipped, nudged, picked].map(\.step.status) == [.done, .done, .done], "\([flipped, nudged, picked].map(\.step.result))")
        #expect(control.current.autoOpenOnAnswer && control.current.fanOutLimit == 12 && control.current.proactive.volume.rawValue == "low")
        #expect(flipped.card?.tree.nodes.contains { $0.action == "undo" } == true)
    }

    @Test func searchShowsACompactListAndABigOneStillCarriesEveryRow() async throws {
        let h = Harness(); defer { h.cleanUp() }
        let tool = settings(h, FakeControl(), SelfUndoLog(launch: "t"))
        _ = try await tool.call(arguments: .init(action: .search, key: "quiet hours"))
        _ = try await tool.call(arguments: .init(action: .search))
        let (small, big) = (cards(h)[0], cards(h)[1])
        #expect(small.isCompact && small.nodes.contains { $0.items?.first?.title == "proactive.quiet_hours" && $0.items?.first?.detail == "off" })
        #expect(!big.isCompact && big.nodes.first { $0.type == .list }?.items?.count == SettingsTool.listLimit)
    }

    @Test func aSearchWithOneHitShowsThatSettingAsATappableRow() async throws {
        let h = Harness(); defer { h.cleanUp() }
        _ = try await settings(h, FakeControl(), SelfUndoLog(launch: "t")).call(arguments: .init(action: .search, key: "fan out"))
        let card = try #require(cards(h).first)
        #expect(card.nodes.contains { $0.mode == .stepper && $0.name == "fan_out_limit" })
    }

    @Test func aModelChainChangeShowsANoticeWithUndoAfterTheConfirm() async throws {
        let h = Harness([.allowOnce]); defer { h.cleanUp() }
        let (control, log) = (FakeControl(), SelfUndoLog(launch: "t"))
        _ = try await ModelsTool(gate: h.gate, control: control, log: log).call(arguments: .init(action: .set, entry: "anthropic:claude-sonnet-5-5"))
        let card = try #require(cards(h).first)
        #expect(card.root.text?.hasPrefix("model:") == true)
        let undo = try undoAction(card)
        #expect(undo.tool == "models")
        #expect(h.presenter.asked.count == 1)
    }

    @Test func aDeniedChainChangeShowsNoCard() async throws {
        let h = Harness([.deny]); defer { h.cleanUp() }
        _ = try await ModelsTool(gate: h.gate, control: FakeControl(), log: SelfUndoLog(launch: "t")).call(arguments: .init(action: .set, entry: "anthropic:claude-sonnet-5-5"))
        #expect(cards(h).isEmpty)
    }

    @Test func connectionsListIsACardAndSwitchingOffIsANoticeWithUndo() async throws {
        let h = Harness(); defer { h.cleanUp() }
        let (control, log) = (FakeControl(), SelfUndoLog(launch: "t"))
        control.link(Connection(kind: .mcp, name: "notes", enabled: true, detail: "stdio"))
        control.link(Connection(kind: .skill, name: "tidy", enabled: true))
        let tool = ConnectionsTool(gate: h.gate, control: control, log: log)
        _ = try await tool.call(arguments: .init(action: .list))
        _ = try await tool.call(arguments: .init(action: .disable, name: "notes"))
        let list = try #require(cards(h).first), notice = try #require(cards(h).last)
        #expect(list.isCompact && list.nodes.first { $0.type == .list }?.items == [.init(title: "notes", detail: "mcp, on"), .init(title: "tidy", detail: "skill, on")])
        let undo = try undoAction(notice)
        #expect(undo == WidgetAction(tool: "connections", args: ["action": "undo", "id": "s1-t"]))
    }

    @Test func markingAnItemDoneIsANoticeWithUndo() async throws {
        let h = Harness(journal: true); defer { h.cleanUp() }
        let tool = MeetingsTool(gate: h.gate, meetings: FakeMeetings(), log: SelfUndoLog(launch: "t"), calendar: testCalendar())
        _ = try await tool.call(arguments: .init(action: .done, meeting: "m1", item: 1))
        let undo = try undoAction(#require(cards(h).first))
        #expect(undo.tool == "meetings")
    }

    @Test func forgettingAndRevisingAMemoryShowNoticesWhoseUndoRevertsThem() async throws {
        var h = Harness([.allowOnce, .allowOnce], journal: true); defer { h.cleanUp() }
        let store = MemoryStore(directory: h.root.appending(path: "memory"), embedder: nil)
        h.system.memory = store
        let cat = try await store.remember("The user's cat is named Pixel.", source: "my cat is Pixel")
        let edit = MemoryEditTool(gate: h.gate, store: store, userWords: "actually fix that")
        _ = try await edit.call(arguments: .init(action: .revise, id: cat.id, text: "The user's cat is named Mochi."))
        let revised = try #require(cards(h).first)
        #expect(revised.root.text == "Changed to: The user's cat is named Mochi.")
        let undo = try undoAction(revised)
        #expect(undo.tool == "memory_edit" && undo.args["action"] == "undo")
        _ = try await edit.call(arguments: .init(action: .undo, id: { if case .text(let id)? = undo.args["id"] { id } else { nil } }()))
        #expect(try #require(await store.fact(id: cat.id)).text == "The user's cat is named Pixel.")
        let memory = MemoryTool(gate: h.gate, store: store, userWords: "forget my cat")
        _ = try await memory.call(arguments: .init(action: .delete, text: cat.id))
        let forgot = try #require(cards(h).last)
        let forgotUndo = try undoAction(forgot)
        #expect(forgot.root.text?.hasPrefix("Forgot:") == true && forgotUndo.tool == "memory_edit")
    }

    @Test func listingMemoriesShowsTheCurrentPageAsACard() async throws {
        var h = Harness(journal: true); defer { h.cleanUp() }
        let store = MemoryStore(directory: h.root.appending(path: "memory"), embedder: nil)
        h.system.memory = store
        for n in 0..<25 { try await store.remember("Fact number \(n) about the user.", source: "q\(n)") }
        let edit = MemoryEditTool(gate: h.gate, store: store, userWords: "")
        _ = try await edit.call(arguments: .init(action: .list, offset: 20))
        let page = try #require(cards(h).first)
        #expect(page.nodes.first { $0.type == .list }?.items?.count == 5 && !page.isCompact)
    }

    private func sources(_ h: Harness, _ control: FakeControl) -> CardSources {
        let sources = CardSources(h.system, tasks: nil, grant: { _ in .granted })
        sources.readSettings(through: control)
        return sources
    }

    /// What the card draws at this moment: its tree read again through the live sources, as the chat does while the card is on screen.
    private func shown(_ tree: WidgetTree, _ sources: CardSources) async -> WidgetNode {
        await tree.filled(at: Date(), { await sources.read($0) }).tree.nodes.first { $0.run != nil }!
    }

    @Test func aControlCardShowsTheSettingNowWhetherItChangedByATapAnUndoOrFromOutside() async throws {
        let h = Harness(); defer { h.cleanUp() }
        let (control, log) = (FakeControl(), SelfUndoLog(launch: "t"))
        let live = sources(h, control)
        #expect(control.current.spokenProgress)
        _ = try await settings(h, control, log).call(arguments: .init(action: .get, key: "spoken_progress"))
        let row = try #require(cards(h).first)
        #expect(row.nodes.first { $0.run != nil }?.value == 1 && row.sources.map(\.target) == ["spoken_progress"])

        _ = try await settings(h, control, log).call(arguments: .init(action: .set, key: "spoken_progress", value: "off"))
        let notice = try #require(cards(h).last)
        #expect(await shown(row, live).value == 0, "the card made before the change shows what the setting is now")

        let undone = await tap(h, control, log, try undoAction(notice))
        #expect(undone.step.status == .done && control.current.spokenProgress)
        #expect(await shown(row, live).value == 1, "an undo puts the toggle back")

        control.edit { $0.spokenProgress = false }
        #expect(await shown(row, live).value == 0, "so does a change made anywhere else")
    }

    @Test func aStepperAndAPickFollowTheirSettingsToo() async throws {
        let h = Harness(); defer { h.cleanUp() }
        let (control, log) = (FakeControl(), SelfUndoLog(launch: "t"))
        let live = sources(h, control)
        let tool = settings(h, control, log)
        for key in ["fan_out_limit", "proactive.volume"] { _ = try await tool.call(arguments: .init(action: .get, key: key)) }
        let (stepper, pick) = (cards(h)[0], cards(h)[1])
        control.edit { $0.fanOutLimit = 20; $0.proactive.volume = .high }
        #expect(await shown(stepper, live).value == 20)
        #expect(await shown(pick, live).value == 3, "a pick shows its place in the list")
        #expect(await shown(pick, live).items?.map(\.title) == ["off", "low", "normal", "high"])
    }

    @Test func aSettingSourceReadsNothingForAKeyThePersonAloneChangesOrOneThatIsNotASettingOrBeforeTheAppHandsOverItsControl() async throws {
        let h = Harness(); defer { h.cleanUp() }
        let live = sources(h, FakeControl())
        for key in ["app_control", "model", "no_such_key", "api_key", "auto_open_on_answer.x"] { #expect(await live.read(WidgetSource(.setting, target: key)) == nil, "\(key)") }
        #expect(await live.read(WidgetSource(.setting, target: "auto_open_on_answer"))?.value == 0)
        #expect(await CardSources(h.system, tasks: nil, grant: { _ in .granted }).read(WidgetSource(.setting, target: "auto_open_on_answer")) == nil)
    }

    @Test func aCardOfSettingsOnlyReadsOnEachChangeAndNeverOnATimer() async throws {
        let h = Harness(); defer { h.cleanUp() }
        let control = FakeControl()
        let tool = settings(h, control, SelfUndoLog(launch: "t"))
        _ = try await tool.call(arguments: .init(action: .get, key: "spoken_progress"))
        let row = try #require(cards(h).first)
        let live = sources(h, control)
        let slept = OSAllocatedUnfairLock(initialState: 0), shown = OSAllocatedUnfairLock(initialState: [Double]())
        let watcher = Task { @MainActor in
            await live.keepFresh(row, sleep: { _ in slept.withLock { $0 += 1 } }, show: { tree in shown.withLock { $0.append(tree.nodes.first { $0.run != nil }?.value ?? -1) } })
        }
        for on in [false, true, false] {
            control.edit { $0.spokenProgress = on }
            while shown.withLock({ $0.last }) != (on ? 1 : 0) { await Task.yield() }
        }
        watcher.cancel()
        await watcher.value
        #expect(slept.withLock { $0 } == 0)
    }
}
