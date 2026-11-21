import os
import Foundation
import Testing
@testable import RHome

@Test func aSpanUnderItsBudgetAndTheFloorLogsNothingAndDoesNotRunItsDetail() {
    let span = Perf.Span("test.quiet", budget: .milliseconds(250))
    var detailRan = false
    #expect(Perf.record(span, elapsed: .milliseconds(10), detail: { detailRan = true; return "k=v" }, logAll: false) == nil)
    #expect(!detailRan)
    #expect(Perf.breaches(of: span) == 0)
}

@Test func aSpanOverItsBudgetLogsTheLineAndCountsABreach() {
    let span = Perf.Span("test.over", budget: .milliseconds(250))
    #expect(Perf.record(span, elapsed: .milliseconds(300), detail: { "tool=read" }, logAll: false) == "perf test.over 300.0 ms budget 250.0 tool=read")
    Perf.record(span, elapsed: .milliseconds(251), logAll: false)
    Perf.record(span, elapsed: .milliseconds(250), logAll: false)
    #expect(Perf.breaches(of: span) == 2)
}

@Test func aSpanAtTheFloorLogsWithoutABudgetAndAUnbudgetedSpanNeverBreaches() {
    let span = Perf.Span("test.floor")
    #expect(Perf.record(span, elapsed: RickLimits.Budget.logFloor, logAll: false) == "perf test.floor 50.0 ms")
    #expect(Perf.record(span, elapsed: .seconds(30), logAll: false) != nil)
    #expect(Perf.breaches(of: span) == 0)
}

@Test func everySpanLogsWhenAllIsSet() {
    let span = Perf.Span("test.all", budget: .seconds(1))
    #expect(Perf.record(span, elapsed: .microseconds(1_500), logAll: true) == "perf test.all 1.5 ms budget 1000.0")
}

@Test func measureReturnsTheValueAndRethrows() async throws {
    struct Boom: Error {}
    #expect(await Perf.measure(.toolCall, "tool=x") { 7 } == 7)
    await #expect(throws: Boom.self) { try await Perf.measure(.toolCall) { throw Boom() } }
    let token = Perf.begin(.configLock)
    Perf.end(token)
}

@Test func theCatalogHasUniqueNames() {
    let names = [Perf.Span.launchTotal, .launchHomePrepare, .launchMigrate, .launchCoreLoad, .launchPrefetchModels, .launchSources, .launchMeetings, .turnPrep, .turnFront, .turnKit, .turnRoute, .turnCatalog, .turnEstimate, .modelPlan, .toolCall, .computerAX, .computerCapture, .computerOCR, .dbStatement, .configLock, .mcpStart, .uiMarkdown, .uiFlush, .memorySearch, .memoryWarm, .dictationStop, .dictationCleanup, .dictationCaret, .dictationInsert].map { "\($0.name)" }
    #expect(Set(names).count == names.count)
}

@Test func anObserverHearsEverySpanThatEndsUntilItIsRemoved() {
    let heard = OSAllocatedUnfairLock(initialState: [String]())
    Perf.observe { name, _ in heard.withLock { $0.append(name) } }
    Perf.end(Perf.begin(.turnGather))
    Perf.observe(nil)
    Perf.end(Perf.begin(.turnRecall))
    #expect(heard.withLock { $0.filter { $0.hasPrefix("turn.") } } == ["turn.gather"])
}
