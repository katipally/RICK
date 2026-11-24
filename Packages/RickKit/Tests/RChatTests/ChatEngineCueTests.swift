import Foundation
import RCore
import Testing
@testable import RChat

@Suite struct ChatEngineCueTests {
    private func run(_ snapshots: [String], stop: Bool = true) async -> (events: [RickEvent], engine: ChatEngine) {
        let engine = ChatEngine(model: ScriptedModel(events: snapshots.map { .textSnapshot($0) } + (stop ? [.stop(.endTurn)] : [])))
        var events: [RickEvent] = []
        for await event in engine.run(ModelRequest(messages: [.user("Hi")])) { events.append(event) }
        return (events, engine)
    }

    @Test func theTextEveryoneReadsIsCleanAndACueFollowsItsSentence() async {
        let raw = "Open the menu. [point:text:File] Then choose Export. [ink:box:7|here] Done."
        let steps = stride(from: 1, through: raw.count, by: 3).map { String(raw.prefix($0)) } + [raw]
        let (events, engine) = await run(steps)
        let snapshots = events.compactMap { event -> String? in if case .textSnapshot(let text) = event { text } else { nil } }
        #expect(snapshots.last == "Open the menu. Then choose Export. Done.")
        #expect(snapshots.allSatisfy { !$0.contains("[") })
        #expect(engine.latestText == "Open the menu. Then choose Export. Done.")
        let cues = events.compactMap { event -> ReplyCue? in if case .cue(let cue) = event { cue } else { nil } }
        #expect(cues == [ReplyCue(action: .point, target: .text("File"), at: 14),
                         ReplyCue(action: .ink, mark: .box, target: .control(7), note: "here", at: 34)])
    }

    @Test func aSnapshotWithASentenceIsDeliveredBeforeItsCue() async {
        let (events, _) = await run(["Click here.", "Click here. [point:3]", "Click here. [point:3] Then wait."])
        var shown = "", ordered = false
        for event in events {
            if case .textSnapshot(let text) = event { shown = text }
            if case .cue(let cue) = event { ordered = shown.utf8.count >= cue.at && shown.hasPrefix("Click here.") }
        }
        #expect(ordered)
        #expect(events.filter { if case .cue = $0 { true } else { false } }.count == 1)
    }

    @Test func aTagLeftOpenAtTheEndOfTheReplyIsShownAsText() async {
        let (events, engine) = await run(["Costs [point:", "Costs [point:"])
        #expect(engine.latestText == "Costs [point:")
        #expect(events.contains { if case .textSnapshot("Costs [point:") = $0 { true } else { false } })
    }

    @Test func aReplyWithoutTagsSendsNoExtraSnapshot() async {
        let (events, _) = await run(["Hello", "Hello there"])
        let texts = events.compactMap { event -> String? in if case .textSnapshot(let text) = event { text } else { nil } }
        #expect(texts == ["Hello", "Hello there"])
    }
}
