import Foundation
import Testing
@testable import RChat
@testable import RTools

@MainActor
struct WidgetToolTests {
    private func tools(_ h: Harness) -> (RenderUITool, UpdateUITool) {
        let board = WidgetBoard(trace: h.trace)
        return (RenderUITool(gate: h.gate, board: board), UpdateUITool(gate: h.gate, board: board))
    }

    private func widgets(_ h: Harness) -> [RickEvent] {
        h.log.all.compactMap { if case .child(let event) = $0, case .widget = event { event } else if case .child(let event) = $0, case .widgetUpdate = event { event } else { nil } }
    }

    private let list = #"{"type":"card","id":"c","text":"Today","children":[{"type":"text","id":"t","text":"Standup"}]}"#

    @Test func renderingShowsACardWithoutAskingAnyone() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (render, _) = tools(h)
        let reply = try await render.call(arguments: .init(tree: list, summary: "Today's plan."))
        #expect(reply.contains("card w") && h.presenter.asked.isEmpty)
        guard case .widget(let id, let tree, let fallback)? = widgets(h).first else { Issue.record("no card event"); return }
        #expect(reply.contains(id) && tree.root.text == "Today" && fallback == "Today's plan.")
    }

    @Test func aRefusedCardTellsTheModelWhyAndShowsNothing() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (render, _) = tools(h)
        let big = #"{"type":"col","children":[\#(Array(repeating: #"{"type":"text","text":"a"}"#, count: 251).joined(separator: ","))]}"#
        let reply = try await render.call(arguments: .init(tree: big, summary: ""))
        #expect(reply.contains("250") && reply.contains("render_ui") && widgets(h).isEmpty)
        #expect(try await render.call(arguments: .init(tree: "{", summary: "")).contains("JSON"))
    }

    @Test func updatingChangesThePartAndRefusesCardsFromOtherTurns() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (render, update) = tools(h)
        _ = try await render.call(arguments: .init(tree: list, summary: "Today."))
        guard case .widget(let id, _, _)? = widgets(h).first else { Issue.record("no card event"); return }
        #expect(try await update.call(arguments: .init(card: id, part: "t", tree: #"{"type":"text","text":"Done"}"#, summary: "")).contains("changed"))
        guard case .widgetUpdate(_, let patch, _)? = widgets(h).last else { Issue.record("no update event"); return }
        #expect(patch.target == "t" && patch.node.text == "Done" && patch.node.id == nil)
        #expect(try await update.call(arguments: .init(card: "w000000", part: "", tree: list, summary: "")).contains("No card"))
        #expect(widgets(h).count == 2)
    }

    private func timerAt(_ h: Harness, _ now: Date) -> (RenderUITool, UpdateUITool) {
        let board = WidgetBoard(trace: h.trace, now: { now })
        return (RenderUITool(gate: h.gate, board: board), UpdateUITool(gate: h.gate, board: board))
    }

    @Test func aTimerGetsItsDeadlineFromRickAndTheModelsOwnIsDiscarded() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let now = Date(timeIntervalSince1970: 1_793_696_400)
        let (render, update) = timerAt(h, now)
        _ = try await render.call(arguments: .init(tree: #"{"type":"col","children":[{"type":"timer","id":"t","value":180,"from":"2020-01-01T00:00:00Z","to":"2020-01-01T00:03:00Z"},{"type":"text","id":"x","text":"a"}]}"#, summary: ""))
        guard case .widget(let id, let tree, _)? = widgets(h).first else { Issue.record("no card event"); return }
        let deadline = try #require(tree.nodes.first { $0.type == .timer }?.deadline)
        #expect(deadline.from == now && deadline.to == now.addingTimeInterval(180))
        _ = try await update.call(arguments: .init(card: id, part: "x", tree: #"{"type":"text","text":"b"}"#, summary: ""))
        guard case .widgetUpdate(_, let plain, _)? = widgets(h).last else { Issue.record("no update event"); return }
        #expect(plain.target == "x")
        _ = try await update.call(arguments: .init(card: id, part: "x", tree: #"{"type":"timer","value":60}"#, summary: ""))
        guard case .widgetUpdate(_, let whole, _)? = widgets(h).last else { Issue.record("no update event"); return }
        let timers = try WidgetTree(root: whole.node).nodes.filter { $0.type == .timer }.compactMap(\.deadline)
        #expect(whole.target == nil && timers.count == 2 && timers.map(\.to.timeIntervalSince1970).sorted() == [now.addingTimeInterval(60), now.addingTimeInterval(180)].map(\.timeIntervalSince1970))
    }

    @Test func aLookupAnswersWithShapesAndShowsNoCard() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (render, _) = tools(h)
        let reply = try await render.call(arguments: .init(tree: "heatmap, date", summary: ""))
        #expect(reply.hasPrefix("Nothing was shown.") && reply.contains(#""type":"heatmap""#) && reply.contains(#""type":"date""#) && widgets(h).isEmpty)
        let unknown = try await render.call(arguments: .init(tree: "heatmap wobble", summary: ""))
        #expect(unknown.contains("Unknown: wobble") && widgets(h).isEmpty)
        #expect(try await render.call(arguments: .init(tree: "wobble", summary: "")).contains("JSON"))
        #expect(try await render.call(arguments: .init(tree: list, summary: "Today.")).contains("card w") && widgets(h).count == 1)
    }

    @Test func aTurnGetsThreeLookupsThenAPlainRefusalAndCardsStillWork() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (render, _) = tools(h)
        for _ in 0..<WidgetGuide.lookupsPerTurn { #expect(try await render.call(arguments: .init(tree: "timer", summary: "")).hasPrefix("Nothing was shown.")) }
        let refused = try await render.call(arguments: .init(tree: "timer", summary: ""))
        #expect(!refused.hasPrefix("Nothing was shown.") && refused.contains("\(WidgetGuide.lookupsPerTurn) times"))
        #expect(try await render.call(arguments: .init(tree: list, summary: "")).contains("card w"))
        #expect(widgets(h).count == 1)
    }

    @Test func aRefusedCardTeachesTheShapeOfThePartThatFailed() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (render, _) = tools(h)
        let reply = try await render.call(arguments: .init(tree: #"{"type":"date","mode":"strip","name":"d","from":"2026-11-03"}"#, summary: ""))
        #expect(reply.contains("together") && reply.contains(#"{"type":"date","mode":"strip""#) && widgets(h).isEmpty)
    }

    @Test func aTurnCannotFloodTheChatWithCards() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (render, _) = tools(h)
        for _ in 0..<WidgetBoard.perTurn { _ = try await render.call(arguments: .init(tree: list, summary: "")) }
        #expect(try await render.call(arguments: .init(tree: list, summary: "")).contains("already showed"))
        #expect(widgets(h).count == WidgetBoard.perTurn)
    }

    @Test func aReadOnlyTurnStillShowsCardsBecauseNothingChanges() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let gate = ToolGate(approver: h.approver, trace: h.trace, readOnly: true)
        let render = RenderUITool(gate: gate, board: WidgetBoard(trace: h.trace))
        #expect(try await render.call(arguments: .init(tree: list, summary: "")).contains("card w"))
    }

    private func liveTools(_ h: Harness, words: String = "", tasks: (any TaskStoring)? = nil) -> (RenderUITool, UpdateUITool) {
        let sources = CardSources(h.system, tasks: tasks, grant: { _ in .granted })
        let board = WidgetBoard(trace: h.trace, sources: sources, taskID: "chat1", userWords: words)
        return (RenderUITool(gate: h.gate, board: board), UpdateUITool(gate: h.gate, board: board))
    }

    private let agenda = #"{"type":"card","text":"Today","children":[{"type":"list","id":"next","source":{"kind":"calendar","limit":2}},{"type":"text","id":"t","text":"Plan"}]}"#

    @Test func aLiveCardCarriesItsFirstSnapshotButTheModelAndLaterTurnsNeverSeeIt() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.events.seed(events: (1...3).map { EventItem(id: "e\($0)", title: "Meeting \($0)", start: testNow().addingTimeInterval(Double($0) * 600), end: testNow().addingTimeInterval(Double($0) * 600 + 300)) })
        let (render, _) = liveTools(h)
        let reply = try await render.call(arguments: .init(tree: agenda, summary: ""))
        #expect(!reply.contains("Meeting") && reply.contains("card w"))
        guard case .widget(_, let tree, let fallback)? = widgets(h).first else { Issue.record("no card event"); return }
        let list = tree.nodes.first { $0.id == "next" }!
        #expect(list.items?.map(\.title) == ["Meeting 1", "Meeting 2"] && list.source?.more == 1 && list.source?.asOf == testNow())
        #expect(!fallback.contains("Meeting") && fallback.contains("[live calendar list]"))
        #expect(!h.log.results.joined().contains("Meeting"))
    }

    @Test func aLiveCardWithNoGrantShowsNotAvailableAndAsksForNothing() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let board = WidgetBoard(trace: h.trace, sources: CardSources(h.system, tasks: nil, grant: { _ in .notAsked }))
        _ = try await RenderUITool(gate: h.gate, board: board).call(arguments: .init(tree: agenda, summary: ""))
        guard case .widget(_, let tree, _)? = widgets(h).first else { Issue.record("no card event"); return }
        #expect(tree.nodes.first { $0.id == "next" }!.liveNotes == ["Not available"] && h.presenter.asked.isEmpty)
        #expect(await h.events.calls.isEmpty)
    }

    @Test func aFilesListOutsideTheWorkspaceIsRefusedWithTheReasonAndShowsNothing() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let files = #"{"type":"list","source":{"kind":"files","target":"~/Documents"}}"#
        let (render, _) = liveTools(h)
        #expect(try await render.call(arguments: .init(tree: files, summary: "")).contains("neither"))
        #expect(widgets(h).isEmpty)
        let named = liveTools(h, words: "what changed in ~/Documents today?").0
        #expect(try await named.call(arguments: .init(tree: files, summary: "")).contains("card w"))
    }

    @Test func aTaskListWithNoTargetShowsTheTaskThatDrewTheCard() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let store = FakeTaskStore()
        await store.put(TaskRecord(id: "chat1", goal: "Plan the week", status: .running, progress: "Reading the calendar"))
        let (render, _) = liveTools(h, tasks: store)
        _ = try await render.call(arguments: .init(tree: #"{"type":"list","source":{"kind":"task"}}"#, summary: ""))
        guard case .widget(_, let tree, _)? = widgets(h).first else { Issue.record("no card event"); return }
        #expect(tree.root.source?.target == "chat1" && tree.root.items?.first?.detail == "running: Reading the calendar")
    }

    @Test func updatingALiveCardReadsAgainAndSendsTheWholeFilledCard() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.events.seed(events: [EventItem(id: "e1", title: "Standup", start: testNow().addingTimeInterval(600), end: testNow().addingTimeInterval(900))])
        let (render, update) = liveTools(h)
        _ = try await render.call(arguments: .init(tree: agenda, summary: ""))
        guard case .widget(let id, _, _)? = widgets(h).first else { Issue.record("no card event"); return }
        _ = try await update.call(arguments: .init(card: id, part: "t", tree: #"{"type":"text","text":"Replan"}"#, summary: ""))
        guard case .widgetUpdate(_, let patch, _)? = widgets(h).last else { Issue.record("no update event"); return }
        let tree = try WidgetTree(root: patch.node)
        #expect(patch.target == nil && tree.nodes.contains { $0.text == "Replan" } && tree.nodes.first { $0.id == "next" }!.items?.first?.title == "Standup")
    }
}

actor FakeTaskStore: TaskStoring {
    private var records: [String: TaskRecord] = [:]
    func put(_ record: TaskRecord) { records[record.id] = record }
    func create(_ record: TaskRecord, events: [RickEvent]) -> TaskRecord { record }
    func update(_ id: TaskID, _ change: @Sendable (inout TaskRecord) throws -> [RickEvent]) -> TaskRecord? { nil }
    func task(_ id: TaskID) -> TaskRecord? { records[id] }
    func knows(_ id: TaskID) -> Bool { records[id] != nil }
    func recent(limit: Int, excluding origin: String?) -> [TaskRecord] { [] }
    func recoverInterrupted() {}
    func importRecords(_ records: [TaskRecord]) -> Int { 0 }
}

@Test func theModelsManualNamesEveryKindOfPart() {
    for kind in WidgetNode.Kind.allCases { #expect(WidgetGuide.manual.contains(kind.rawValue), "\(kind)") }
}

@MainActor @Test func theManualStaysCheapSoRenderUIFitsSmallWindows() {
    let h = Harness()
    defer { h.cleanUp() }
    let render = RenderUITool(gate: h.gate, board: WidgetBoard(trace: h.trace))
    #expect(ToolDeferral.cost(render) <= 450, "\(ToolDeferral.cost(render))")
}
