import Foundation
import Testing
@testable import RChat

@MainActor
private func until(_ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
}

@MainActor
private final class StillClock {
    var offset = Duration.zero
    let start = ContinuousClock.now
    var now: ContinuousClock.Instant { start + offset }
}

private func standard(_ name: String = "calendar") -> ApprovalRequest { .init(tool: name, action: "create", summary: "Add \(name)", risk: .reversibleWrite) }
private func high(_ name: String = "shell") -> ApprovalRequest { .init(tool: name, action: "run", summary: "Run in /tmp:\nls -la", risk: .system) }

@MainActor
private func ask(_ presenter: InlineApprovalPresenter, _ request: ApprovalRequest) async -> Task<ApprovalDecision, Never> {
    let before = presenter.queue.count
    let task = Task { @MainActor in await presenter.present(request) }
    await until { presenter.queue.count == before + 1 }
    return task
}

@MainActor
struct InlineApprovalPresenterTests {
    @Test func requestsQueueFirstInFirstOutOneAtATime() async {
        let presenter = InlineApprovalPresenter(armingDelay: .zero, advanceDelay: .zero)
        let first = await ask(presenter, standard("a"))
        let second = await ask(presenter, standard("b"))
        let third = await ask(presenter, standard("c"))
        #expect(presenter.queue.map(\.request.tool) == ["a", "b", "c"])
        #expect(presenter.current?.request.tool == "a")
        presenter.decide(.allowOnce)
        #expect(await first.value == .allowOnce)
        #expect(presenter.current?.request.tool == "b")
        presenter.decide(.deny)
        #expect(await second.value == .deny)
        presenter.decide(.alwaysAllow)
        #expect(await third.value == .alwaysAllow)
        #expect(presenter.current == nil)
    }

    @Test func aDecisionResumesOnceAndLaterDecisionsDoNothing() async {
        let presenter = InlineApprovalPresenter()
        let task = await ask(presenter, standard())
        presenter.decide(.allowOnce)
        presenter.decide(.deny)
        presenter.cancelAll()
        #expect(await task.value == .allowOnce)
        #expect(presenter.queue.isEmpty)
        presenter.decide(.deny)
    }

    @Test func cancellingTheAskerDeniesOnlyThatRequest() async {
        let presenter = InlineApprovalPresenter()
        let first = await ask(presenter, standard("a"))
        let second = await ask(presenter, standard("b"))
        second.cancel()
        #expect(await second.value == .deny)
        #expect(presenter.queue.map(\.request.tool) == ["a"])
        first.cancel()
        #expect(await first.value == .deny)
        #expect(presenter.queue.isEmpty)
    }

    @Test func aTaskCancelledBeforeAskingNeverQueues() async {
        let presenter = InlineApprovalPresenter()
        let task = Task { @MainActor in
            while !Task.isCancelled { await Task.yield() }
            return await presenter.present(standard())
        }
        task.cancel()
        #expect(await task.value == .deny)
        #expect(presenter.queue.isEmpty)
    }

    @Test func cancelAllDeniesEveryWaitingRequestAndIsRepeatable() async {
        let presenter = InlineApprovalPresenter()
        let tasks = [await ask(presenter, standard("a")), await ask(presenter, high("b")), await ask(presenter, standard("c"))]
        presenter.cancelAll()
        presenter.cancelAll()
        for task in tasks { #expect(await task.value == .deny) }
        #expect(presenter.queue.isEmpty)
        #expect(presenter.isArmed)
    }

    @Test func highRiskCanBeAlwaysAllowedOnceArmed() async {
        let presenter = InlineApprovalPresenter(armingDelay: .zero, advanceDelay: .zero)
        let risky = await ask(presenter, high())
        await until { presenter.isArmed }
        presenter.decide(.alwaysAllow)
        #expect(await risky.value == .alwaysAllow)
        let safe = await ask(presenter, standard())
        presenter.decide(.alwaysAllow)
        #expect(await safe.value == .alwaysAllow)
    }

    @Test func highRiskIgnoresAllowUntilArmedButDenyWorks() async {
        let presenter = InlineApprovalPresenter(armingDelay: .milliseconds(250))
        let risky = await ask(presenter, high())
        #expect(!presenter.isArmed)
        presenter.decide(.allowOnce)
        presenter.decide(.alwaysAllow)
        #expect(presenter.current != nil)
        await until { presenter.isArmed }
        #expect(presenter.isArmed)
        presenter.decide(.allowOnce)
        #expect(await risky.value == .allowOnce)

        let denied = await ask(presenter, high())
        #expect(!presenter.isArmed)
        presenter.decide(.deny)
        #expect(await denied.value == .deny)
    }

    @Test func standardRequestsAreArmedImmediatelyAndEachHighRiskHeadRearms() async {
        let presenter = InlineApprovalPresenter(armingDelay: .milliseconds(250))
        let safe = await ask(presenter, standard())
        let risky = await ask(presenter, high())
        #expect(presenter.isArmed)
        presenter.decide(.allowOnce)
        #expect(await safe.value == .allowOnce)
        #expect(!presenter.isArmed)
        presenter.decide(.allowOnce)
        #expect(presenter.current != nil)
        await until { presenter.isArmed }
        presenter.decide(.allowOnce)
        #expect(await risky.value == .allowOnce)
    }

    @Test func aDoubleClickOnAllowCannotApproveTheNextStandardRequest() async {
        let presenter = InlineApprovalPresenter(advanceDelay: .milliseconds(250))
        let first = await ask(presenter, standard("a"))
        let second = await ask(presenter, standard("b"))
        presenter.decide(.allowOnce)
        presenter.decide(.allowOnce)
        presenter.decide(.alwaysAllow)
        #expect(await first.value == .allowOnce)
        #expect(presenter.current?.request.tool == "b")
        #expect(!presenter.isArmed)
        presenter.cardAppeared(presenter.current!.id)
        presenter.decide(.allowOnce)
        #expect(presenter.current != nil)
        await until { presenter.isArmed }
        presenter.decide(.allowOnce)
        #expect(await second.value == .allowOnce)
        #expect(presenter.isArmed)
    }

    @Test func aRequestThatArrivesRightAfterAnAnswerWaitsOutTheSameDelay() async {
        let clock = StillClock()
        let presenter = InlineApprovalPresenter(advanceDelay: .milliseconds(250), now: { clock.now })
        let first = await ask(presenter, standard("a"))
        presenter.decide(.allowOnce)
        #expect(await first.value == .allowOnce)
        #expect(presenter.isArmed, "nothing is waiting")
        let second = await ask(presenter, standard("b"))
        #expect(!presenter.isArmed)
        presenter.decide(.allowOnce)
        #expect(presenter.current != nil)
        await until { presenter.isArmed }
        presenter.decide(.allowOnce)
        #expect(await second.value == .allowOnce)
        clock.offset += .milliseconds(300)
        let later = await ask(presenter, standard("c"))
        #expect(presenter.isArmed, "a request long after an answer is not held back")
        presenter.cancelAll()
        #expect(await later.value == .deny)
    }

    @Test func denyIsNeverHeldBackAfterTheQueueAdvances() async {
        let presenter = InlineApprovalPresenter(advanceDelay: .milliseconds(250))
        let first = await ask(presenter, standard("a"))
        let second = await ask(presenter, standard("b"))
        presenter.decide(.allowOnce)
        presenter.decide(.deny)
        #expect(await first.value == .allowOnce)
        #expect(await second.value == .deny)
        #expect(presenter.isArmed)
    }

    @Test func aCardCanOnlyAnswerItsOwnRequest() async {
        let presenter = InlineApprovalPresenter(armingDelay: .zero, advanceDelay: .zero)
        let first = await ask(presenter, standard("a"))
        let staleID = presenter.current!.id
        let second = await ask(presenter, standard("b"))
        presenter.decide(.allowOnce, for: staleID)
        #expect(await first.value == .allowOnce)
        presenter.decide(.allowOnce, for: staleID)
        presenter.decide(.deny, for: UUID())
        #expect(presenter.current?.request.tool == "b")
        presenter.decide(.deny, for: presenter.current!.id)
        #expect(await second.value == .deny)
    }

    @Test func aHighRiskCardRearmsWhenItReachesTheScreen() async {
        let presenter = InlineApprovalPresenter(armingDelay: .milliseconds(250))
        let risky = await ask(presenter, high())
        await until { presenter.isArmed }
        presenter.cardAppeared(UUID())
        #expect(presenter.isArmed)
        presenter.cardAppeared(presenter.current!.id)
        #expect(!presenter.isArmed)
        presenter.decide(.allowOnce)
        #expect(presenter.current != nil)
        await until { presenter.isArmed }
        presenter.decide(.allowOnce)
        #expect(await risky.value == .allowOnce)
    }

    @Test func summaryIsSplitIntoHeadlineAndExactDetail() {
        #expect(high().headline == "Run in /tmp:")
        #expect(high().detail == "ls -la")
        #expect(standard().headline == "Add calendar")
        #expect(standard().detail.isEmpty)
    }

    @Test func cancelAllKeepingLeavesWhatThePredicateHoldsAndDeniesTheRest() async {
        let presenter = InlineApprovalPresenter(armingDelay: .zero, advanceDelay: .zero)
        var chat = standard("chat"), background = standard("background"), child = standard("child")
        chat.taskID = "chat1"; background.taskID = "bg1"; child.taskID = "sub1"; child.parentTaskID = "bg1"
        let first = await ask(presenter, chat)
        let second = await ask(presenter, background)
        let third = await ask(presenter, child)
        presenter.cancelAll(keeping: { $0.taskID == "bg1" || $0.parentTaskID == "bg1" })
        #expect(await first.value == .deny)
        #expect(presenter.queue.map(\.request.tool) == ["background", "child"] && presenter.current?.request.tool == "background")
        presenter.decide(.allowOnce)
        #expect(await second.value == .allowOnce)
        presenter.decide(.deny)
        #expect(await third.value == .deny)
        presenter.cancelAll()
        #expect(presenter.queue.isEmpty && presenter.isArmed)
    }

    @Test func cancelAllWithoutAPredicateStillDeniesEveryRequest() async {
        let presenter = InlineApprovalPresenter()
        var held = standard("held")
        held.taskID = "bg1"
        let first = await ask(presenter, held)
        let second = await ask(presenter, standard("other"))
        presenter.cancelAll()
        let denied = [await first.value, await second.value]
        #expect(denied == [.deny, .deny] && presenter.queue.isEmpty)
    }
}
