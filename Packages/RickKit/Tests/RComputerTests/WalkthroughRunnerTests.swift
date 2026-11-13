import CoreGraphics
import Foundation
import Testing
@testable import RComputer

@MainActor
private final class FakeStage: WalkthroughStage {
    var screen: [String: ElementSighting] = [:]
    private(set) var locates: [String] = []
    private(set) var spoken: [String] = []
    private(set) var pointedAt: [CGRect?] = []
    private(set) var watching: [String] = []
    private(set) var finished = 0
    var send: (@MainActor @Sendable (WalkthroughEvent) -> Void)?

    func locate(app: String, role: String, title: String) async -> ElementSighting? { locates.append(title); return screen[title] }
    func present(_ line: String, at sighting: ElementSighting?) async { spoken.append(line); pointedAt.append(sighting?.frame) }
    func watch(app: String, _ send: @escaping @MainActor @Sendable (WalkthroughEvent) -> Void) { watching.append(app); self.send = send }
    func finish() { finished += 1 }
}

private func sighting(_ x: CGFloat, value: String = "", focused: Bool = false) -> ElementSighting { ElementSighting(frame: CGRect(x: x, y: 10, width: 40, height: 20), value: value, focused: focused) }

private func step(_ title: String, expecting target: String, _ condition: WalkthroughExpect.Condition = .appears, text: String = "") -> WalkthroughStep {
    WalkthroughStep(instruction: "Click \(title).", anchor: WalkthroughAnchor(app: "Notes", role: "button", title: title), expect: WalkthroughExpect(condition: condition, title: target, text: text))
}

@MainActor
private func settle(_ until: () -> Bool) async {
    for _ in 0..<200 where !until() { try? await Task.sleep(for: .milliseconds(5)) }
}

@MainActor
private final class SilenceCount { var stops = 0 }

@MainActor
@Suite(.serialized)
struct WalkthroughRunnerTests {
    @Test func aChangeAloneDoesNotAdvanceUntilExpectHolds() async {
        let stage = FakeStage()
        stage.screen = ["Share": sighting(5)]
        let runner = WalkthroughRunner(steps: [step("Share", expecting: "Dialog"), step("Send", expecting: "Sent")], stage: stage)
        let run = Task { await runner.run() }
        await settle { stage.spoken.count == 1 }
        runner.send(.change)
        await settle { stage.locates.count >= 2 }
        #expect(runner.index == 0 && stage.spoken.count == 1)
        stage.screen["Dialog"] = sighting(9)
        runner.send(.change)
        await settle { stage.spoken.count == 2 }
        #expect(runner.index == 1)
        runner.cancel()
        _ = await run.value
    }

    @Test func nextAdvancesAndStopEnds() async {
        let stage = FakeStage()
        stage.screen = ["A": sighting(1), "B": sighting(2)]
        let runner = WalkthroughRunner(steps: [step("A", expecting: "X"), step("B", expecting: "Y")], stage: stage)
        let run = Task { await runner.run() }
        await settle { stage.spoken.count == 1 }
        runner.send(.next)
        await settle { stage.spoken.count == 2 }
        runner.send(.stop)
        #expect(await run.value == .stopped)
        #expect(stage.finished == 1)
    }

    @Test func everyStepReadsTheAnchorAgainSoAMovedControlIsFollowed() async {
        let stage = FakeStage()
        stage.screen = ["A": sighting(1)]
        let runner = WalkthroughRunner(steps: [step("A", expecting: "X"), step("A", expecting: "Y")], stage: stage)
        let run = Task { await runner.run() }
        await settle { stage.spoken.count == 1 }
        stage.screen["A"] = sighting(700)
        runner.send(.next)
        await settle { stage.spoken.count == 2 }
        #expect(stage.pointedAt[0]?.minX == 1 && stage.pointedAt[1]?.minX == 700)
        runner.send(.next)
        #expect(await run.value == .finished)
    }

    @Test func anUnresolvableAnchorFallsBackToWordsAndStillWaits() async {
        let stage = FakeStage()
        let runner = WalkthroughRunner(steps: [step("Ghost", expecting: "X")], stage: stage)
        let run = Task { await runner.run() }
        await settle { stage.spoken.count == 1 }
        #expect(stage.pointedAt == [nil] && stage.spoken[0].contains("Ghost") && stage.spoken[0].contains("Notes"))
        runner.send(.next)
        #expect(await run.value == .finished)
    }

    @Test func valueAndFocusExpectationsReadTheLiveState() async {
        let stage = FakeStage()
        stage.screen = ["Name": sighting(1, value: "Draft"), "Box": sighting(2, focused: false)]
        let runner = WalkthroughRunner(steps: [step("Name", expecting: "Name", .valueContains, text: "report"), step("Box", expecting: "Box", .focused)], stage: stage)
        let run = Task { await runner.run() }
        await settle { stage.spoken.count == 1 }
        runner.send(.change)
        await settle { stage.locates.count >= 2 }
        #expect(runner.index == 0)
        stage.screen["Name"] = sighting(1, value: "Quarterly Report")
        runner.send(.change)
        await settle { stage.spoken.count == 2 }
        stage.screen["Box"] = sighting(2, focused: true)
        runner.send(.change)
        #expect(await run.value == .finished)
    }

    @Test func theTargetQuittingEndsTheWalkthroughAndCleansUp() async {
        let stage = FakeStage()
        stage.screen = ["A": sighting(1)]
        let runner = WalkthroughRunner(steps: [step("A", expecting: "X")], stage: stage)
        let run = Task { await runner.run() }
        await settle { stage.spoken.count == 1 }
        stage.send?(.targetGone)
        #expect(await run.value == .targetGone && stage.finished == 1 && WalkthroughRunner.active == nil)
    }

    @Test func cancellingTheTaskCleansUp() async {
        let stage = FakeStage()
        stage.screen = ["A": sighting(1)]
        let runner = WalkthroughRunner(steps: [step("A", expecting: "X")], stage: stage)
        let run = Task { await runner.run() }
        await settle { stage.spoken.count == 1 }
        run.cancel()
        #expect(await run.value == .cancelled && stage.finished == 1 && WalkthroughRunner.active == nil)
    }
    @Test func aFloodOfChangesNeverEvictsStop() async {
        let stage = FakeStage()
        stage.screen = ["A": sighting(1)]
        let runner = WalkthroughRunner(steps: [step("A", expecting: "X")], stage: stage)
        let run = Task { await runner.run() }
        await settle { stage.spoken.count == 1 }
        runner.send(.change)
        runner.send(.stop)
        for _ in 0..<200 { runner.send(.change) }
        #expect(await run.value == .stopped)
    }

    @Test func aLateFinishDoesNotSilenceTheNewerRun() async {
        let count = SilenceCount()
        let older = ScreenWalkthrough(stopSpeech: { count.stops += 1 }), newer = ScreenWalkthrough(stopSpeech: { count.stops += 1 })
        await older.present("one", at: nil)
        await newer.present("two", at: nil)
        older.finish()
        #expect(count.stops == 0)
        newer.finish()
        #expect(count.stops == 1)
    }
}
