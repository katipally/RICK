import Foundation
import Testing
@testable import RChat

private func open(_ steps: Int = 2) -> PlanState {
    let state = PlanState()
    state.replace((0..<steps).map { PlanState.Item(step: "Step \($0)", status: $0 == 0 ? .in_progress : .pending) })
    return state
}

@Test func aRepeatOfOneRouteNeverExhaustsAStep() {
    let plan = open()
    for _ in 0..<5 { #expect(plan.failure(route: "computer.click", reads: false, evidence: "no effect")?.contains("exhausted") == false) }
    #expect(plan.items[0].failures == 1)
}

@Test func threeDistinctRoutesExhaustAStep() {
    let plan = open()
    _ = plan.failure(route: "app.run", reads: false, evidence: "bad")
    _ = plan.failure(route: "computer.set", reads: false, evidence: "bad")
    #expect(plan.failure(route: "computer.click", reads: false, evidence: "bad")?.contains("Routes are exhausted") == true)
}

@Test func readsAreNotCountedAndATransientErrorCountsTheSecondTimeOfARoute() {
    let plan = open()
    #expect(plan.failure(route: "computer.look", reads: true, evidence: "bad") == nil)
    #expect(plan.failure(route: "computer.click", reads: false, evidence: "Timed out waiting for the window") == nil)
    #expect(plan.failure(route: "computer.set", reads: false, evidence: "Element not found") == nil)
    #expect(plan.items[0].failures == 0)
    #expect(plan.failure(route: "computer.click", reads: false, evidence: "Timed out again") != nil)
    #expect(plan.items[0].failedRoutes == ["computer.click"])
    #expect(plan.failure(route: "computer.set", reads: false, evidence: "Element not found") != nil)
    #expect(plan.failure(route: "app.run", reads: false, evidence: "try again later") == nil)
    #expect(plan.failure(route: "app.run", reads: false, evidence: "try again later")?.contains("Routes are exhausted") == true)
}

@Test func theReminderComesBackAfterThePlanChangesMateriallyAndNotAfterAnIdenticalOne() {
    let plan = open()
    #expect(plan.reminder() != nil && plan.reminder() == nil)
    plan.replace(plan.items)
    #expect(plan.reminder() == nil)
    var changed = plan.items
    changed[0].status = .completed; changed[1].status = .in_progress
    plan.replace(changed)
    #expect(plan.reminder()?.contains("next: step 2 (Step 1)") == true)
}

@Test func stepsMarkedBlockedOrCancelledAreNotOpen() {
    let plan = PlanState()
    plan.replace([.init(step: "A", status: .completed), .init(step: "B", status: .blocked), .init(step: "C", status: .cancelled)])
    #expect(plan.reminder() == nil && plan.failure(route: "computer.click", reads: false, evidence: "bad") == nil && plan.completion == nil)
}

@Test func onlyAHostCheckedPlanIsVerified() {
    let checked = PlanState(), trusted = PlanState()
    checked.replace([.init(step: "A", status: .completed, proof: .checked("saw"))])
    trusted.replace([.init(step: "A", status: .completed, proof: .unverified("no check"))])
    #expect(checked.completion?.verified == true && trusted.completion?.verified == false)
}

@Test func aReplyThatNamesAHardBlockIsRecognised() {
    for text in ["The site shows a CAPTCHA.", "You need to sign in first.", "Rick lacks permission for that.", "You declined the card.", "I am blocked here."] { #expect(ReplyText.statesBlock(text), "\(text)") }
    for text in ["Done, the note is saved.", "Opened Settings."] { #expect(!ReplyText.statesBlock(text), "\(text)") }
}
