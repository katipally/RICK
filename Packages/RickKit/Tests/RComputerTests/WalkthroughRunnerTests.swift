import CoreGraphics
import Foundation
import Testing
@testable import RComputer

@MainActor
private final class FakeStage: WalkthroughStage {
    var screen: [String: ElementSighting] = [:]
    /// Controls the app has but does not draw, such as the items of a closed menu.
    var hidden: Set<String> = []
    private(set) var locates: [String] = []
    private(set) var spoken: [String] = []
    private(set) var pointedAt: [CGRect?] = []
    private(set) var watching: [String] = []
    private(set) var finished = 0
    var send: (@MainActor @Sendable (WalkthroughEvent) -> Void)?

    func locate(app: String, role: String, title: String) async -> ElementSighting? { locates.append(title); return screen[title] }
    func exists(app: String, role: String, title: String) async -> Bool { screen[title] != nil || hidden.contains(title) }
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

    @Test func anAnchorTheAppHasButDoesNotDrawFallsBackToWordsAndStillWaits() async {
        let stage = FakeStage()
        stage.hidden = ["Ghost"]
        let runner = WalkthroughRunner(steps: [step("Ghost", expecting: "X")], stage: stage)
        let run = Task { await runner.run() }
        await settle { stage.spoken.count == 1 }
        #expect(stage.pointedAt == [nil] && stage.spoken[0].contains("Ghost") && stage.spoken[0].contains("Notes"))
        runner.send(.next)
        #expect(await run.value == .finished)
    }

    @Test func aControlThatIsNotInTheAppEndsTheRunBeforePointingAtNothingAndRemembersTheStep() async {
        let stage = FakeStage()
        let runner = WalkthroughRunner(steps: [step("Show Hidden Files", expecting: "X")], stage: stage)
        #expect(await runner.run() == .anchorNotFound)
        #expect(stage.pointedAt == [nil] && stage.spoken.count == 1 && stage.spoken[0].contains("Show Hidden Files") && stage.spoken[0].contains("stopping"))
        #expect(stage.finished == 1 && WalkthroughRunner.active == nil)
        #expect(WalkthroughRunner.lastMiss?.position == 0 && WalkthroughRunner.lastMiss?.step.anchor.title == "Show Hidden Files")
    }

    @Test func aLaterStepWaitsForTheWindowTheStepBeforeOpenedAndEndsOnlyIfItNeverShows() async {
        let stage = FakeStage()
        stage.screen = ["A": sighting(1)]
        let runner = WalkthroughRunner(steps: [step("A", expecting: "X"), step("Dialog button", expecting: "Y")], stage: stage)
        let run = Task { await runner.run() }
        await settle { stage.spoken.count == 1 }
        let opening = Task { try? await Task.sleep(for: .milliseconds(300)); stage.screen["Dialog button"] = sighting(8) }
        runner.send(.next)
        await settle { stage.spoken.count == 2 }
        #expect(stage.pointedAt.last??.minX == 8, "found within the wait, so it is pointed at")
        await opening.value
        runner.send(.next)
        #expect(await run.value == .finished && WalkthroughRunner.lastMiss == nil)

        let gone = FakeStage()
        gone.screen = ["A": sighting(1)]
        let missing = WalkthroughRunner(steps: [step("A", expecting: "X"), step("Made up", expecting: "Y")], stage: gone)
        let second = Task { await missing.run() }
        await settle { gone.spoken.count == 1 }
        missing.send(.next)
        #expect(await second.value == .anchorNotFound && WalkthroughRunner.lastMiss?.position == 1 && gone.pointedAt == [CGRect(x: 1, y: 10, width: 40, height: 20), nil])
    }

    @Test func preflightNamesTheFirstStepWhoseControlIsNotInTheAppAndTellsTheModelWhatToReadNext() async {
        let stage = FakeStage()
        stage.screen = ["Share": sighting(5)]
        stage.hidden = ["Save"]
        #expect(await WalkthroughRunner.preflight([step("Share", expecting: "X")], stage: stage) == nil)
        #expect(await WalkthroughRunner.preflight([step("Save", expecting: "X")], stage: stage) == nil, "an item of a closed menu is in the app")
        #expect(await WalkthroughRunner.preflight([], stage: stage) == nil)
        let miss = await WalkthroughRunner.preflight([step("Show Hidden Files", expecting: "X")], stage: stage)
        #expect(miss?.hasPrefix("anchor_not_found:") == true && miss?.contains("Show Hidden Files") == true && miss?.contains("Notes") == true && miss?.contains("get_window_state") == true && miss?.contains("did not point") == true, "\(miss ?? "")")
        let later = await WalkthroughRunner.preflight([step("Share", expecting: "X"), step("Dialog", expecting: "Y")], stage: stage)
        #expect(later == nil, "only the first step can be told now")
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

    @Test func aSightedStepBoxesTheControlAndGlidesTheCursorToItsCenterWhileAMissingOneOnlyLabels() async {
        final class Log { var drawn: [BoardItem] = [], glides: [CGPoint] = [] }
        let log = Log()
        let stage = ScreenWalkthrough(say: nil, stopSpeech: nil, draw: { log.drawn += $0 }, glide: { log.glides.append($0) })
        let seen = sighting(100)
        await stage.present("Click Share.", at: seen)
        #expect(log.drawn.count == 1 && log.drawn[0].kind == .box && log.drawn[0].anchor == .rect(seen.frame) && log.drawn[0].text == "Click Share.")
        #expect(log.glides == [CGPoint(x: seen.frame.midX, y: seen.frame.midY)])
        await stage.present("Look for it.", at: nil)
        #expect(log.drawn.count == 2 && log.drawn[1].kind == .label && log.drawn[1].id == log.drawn[0].id, "the same ink is replaced")
        #expect(log.glides.count == 1, "no sighting, nowhere to point")
        stage.finish()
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
