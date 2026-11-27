import Foundation
import RCore
import Testing
@testable import RPhone

struct MacStepMapperTests {
    private let at = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aToolRunsAsOneStepThatIsFinishedInPlace() {
        var mapper = MacStepMapper()
        let started = mapper.apply(.toolStarted(name: "files", id: "c1", argument: "read notes.txt"), at: at)
        #expect(started.steps.map(\.n) == [1] && started.steps.first?.status == .running && started.immediate, "the first step does not wait for the coalescing window")
        let finished = mapper.apply(.toolFinished(name: "files", id: "c1", status: .done, result: "ok", ms: 12), at: at)
        #expect(finished.steps.first?.n == 1 && finished.steps.first?.status == .ok && finished.steps.first?.ms == 12 && finished.steps.first?.detail == "ok")
        #expect(!mapper.apply(.toolStarted(name: "web", id: "c2", argument: nil), at: at).immediate)
        #expect(mapper.count == 2)
    }

    @Test func aFinishWithNoOpenStepAddsNothing() {
        var mapper = MacStepMapper()
        #expect(mapper.apply(.toolFinished(name: "files", id: "ghost"), at: at) == MacStepChange())
    }

    @Test func aDeniedOrFailedToolShowsAsRefusedOrFailed() {
        var mapper = MacStepMapper()
        _ = mapper.apply(.toolStarted(name: "shell", id: "a"), at: at)
        _ = mapper.apply(.toolStarted(name: "shell", id: "b"), at: at)
        #expect(mapper.apply(.toolFinished(name: "shell", id: "a", status: .denied), at: at).steps.first?.status == .refused)
        #expect(mapper.apply(.toolFinished(name: "shell", id: "b", status: .failed), at: at).steps.first?.status == .failed)
    }

    @Test func secretsInAResultAreRedactedAndTheDetailIsCapped() {
        var mapper = MacStepMapper()
        _ = mapper.apply(.toolStarted(name: "shell", id: "a"), at: at)
        let long = "key sk-ant-api03-" + String(repeating: "A", count: 60) + " " + String(repeating: "x", count: 5_000)
        let detail = mapper.apply(.toolFinished(name: "shell", id: "a", status: .done, result: long), at: at).steps.first?.detail ?? ""
        #expect(detail.count <= MacStepMapper.detailCap && !detail.contains("sk-ant-api03-AAAA"))
    }

    @Test func stepsStopAtTwoHundredAndOneOverflowRowCountsTheRest() {
        var mapper = MacStepMapper()
        for index in 0..<WorkLimits.maxStepsPerTask { #expect(mapper.apply(.notice(text: "step \(index)"), at: at).steps.first?.n == index + 1) }
        let first = mapper.apply(.notice(text: "one more"), at: at).steps.first
        let second = mapper.apply(.notice(text: "and another"), at: at).steps.first
        #expect(first?.n == WorkLimits.maxStepsPerTask + 1 && second?.n == WorkLimits.maxStepsPerTask + 1, "the overflow summary is one row that is rewritten")
        #expect(second?.title == "2 more steps" && mapper.count == WorkLimits.maxStepsPerTask + 1)
    }

    @Test func aRestartedRelayContinuesTheNumbering() {
        var mapper = MacStepMapper(resumingAt: 7)
        #expect(mapper.apply(.notice(text: "next"), at: at).steps.first?.n == 8)
        #expect(MacStepMapper(resumingAt: 10_000).count == WorkLimits.maxStepsPerTask)
    }

    @Test func titlesAreCutOnACharacterBoundaryNeverInsideAGrapheme() {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        let text = String(repeating: family, count: WorkLimits.titleMax + 5)
        var mapper = MacStepMapper()
        let title = mapper.apply(.notice(text: text), at: at).steps.first?.title ?? ""
        #expect(title.count == WorkLimits.titleMax && title == String(repeating: family, count: WorkLimits.titleMax))
    }

    @Test func anApprovalIsShownRightAwayAndResolvedInPlace() {
        var mapper = MacStepMapper()
        let asked = mapper.apply(.approvalRequested(id: "p1", tool: "files", action: "trash", summary: "s", risk: .destructive, expiresAt: at), at: at)
        #expect(asked.immediate && asked.steps.first?.kind == .approval && asked.steps.first?.title == "Needs your OK: files")
        #expect(mapper.apply(.approvalResolved(id: "p1", decision: .deny, by: .phone), at: at).steps.first?.status == .refused)
    }

    @Test func aQuestionSetsTheProgressLineAndAsksForInputWithoutAStep() {
        var mapper = MacStepMapper()
        let change = mapper.apply(.question(id: "q", text: "Which folder?", options: []), at: at)
        #expect(change.needsInput && change.immediate && change.steps.isEmpty && change.progress?.hasSuffix("Which folder?") == true)
        #expect(mapper.count == 0)
    }
}
