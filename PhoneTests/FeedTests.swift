import Foundation
import RCore
import Testing
@testable import Rick

@Test func aReplyIsFoldedFromItsEventsAndAnEventDeliveredTwiceCountsOnce() {
    var feed = Feed()
    let events = [envelope(1, .taskCreated(goal: "Find the budget", origin: "phone")), envelope(2, .textDelta(text: "Found ")), envelope(3, .textDelta(text: "it."))]
    for event in events + events { feed.apply(event) }
    let turn = feed.turn("t_1")
    #expect(turn?.goal == "Find the budget")
    #expect(turn?.reply.text == "Found it.")
    #expect(feed.cursor == 3)
}

@Test func anApprovalIsPendingUntilResolvedAndAReplayCannotBringItBack() {
    var feed = Feed()
    let asked = envelope(2, .approvalRequested(id: "a_1", tool: "mail", action: "Send email", summary: "To Alex", risk: .externalEffect, expiresAt: .distantFuture))
    feed.apply(envelope(1, .taskCreated(goal: "Email", origin: "phone")))
    feed.apply(asked)
    #expect(feed.pendingApprovals.map(\.id) == ["a_1"])
    #expect(feed.pendingApprovals.first?.taskID == "t_1")
    feed.apply(envelope(3, .approvalResolved(id: "a_1", decision: .deny, by: .notch)))
    feed.apply(asked)
    #expect(feed.pendingApprovals.isEmpty)
}

@Test func theMacsApprovalListReplacesWhatThePhoneThought() {
    var feed = Feed()
    feed.apply(envelope(1, .approvalRequested(id: "old", tool: "x", action: "a", summary: "", risk: .system, expiresAt: .distantFuture)))
    feed.setApprovals([ApprovalCard(id: "new", taskID: "t_1", tool: "x", action: "a", summary: "", risk: .system, expiresAt: .distantFuture)])
    #expect(feed.pendingApprovals.map(\.id) == ["new"])
}

@Test func aColdFeedFollowsAfterTheNewestEventButAWarmOneKeepsItsCursor() {
    var feed = Feed()
    feed.merge([TaskRecord(id: "a", goal: "A", lastSeq: 40), TaskRecord(id: "b", goal: "B", lastSeq: 90)])
    #expect(feed.cursor == 90)
    feed.apply(envelope(91, "a", .textDelta(text: "x")))
    feed.merge([TaskRecord(id: "a", goal: "A", lastSeq: 500)])
    #expect(feed.cursor == 91)
}

@Test func tasksSortOldestFirstAndASavedReportShowsUntilEventsArrive() {
    var feed = Feed()
    let early = TaskRecord(id: "e", goal: "Early", status: .completed, report: "Done early.", createdAt: Date(timeIntervalSince1970: 10))
    let late = TaskRecord(id: "l", goal: "Late", status: .running, createdAt: Date(timeIntervalSince1970: 20))
    feed.merge([late, early])
    #expect(feed.turns.map(\.id) == ["e", "l"])
    #expect(feed.turn("e")?.reply.text == "Done early.")
    feed.apply(envelope(5, "l", .textDelta(text: "Hi")))
    var changed = late; changed.status = .completed; changed.report = "Different"
    feed.merge([changed])
    #expect(feed.turn("l")?.reply.text == "Hi")
    #expect(feed.turn("l")?.status == .completed)
}

@Test func restartingATaskLetsItsWholeHistoryReplay() {
    var feed = Feed()
    feed.apply(envelope(9, .textDelta(text: "late")))
    feed.restart("t_1")
    feed.apply(envelope(2, .textDelta(text: "first ")))
    feed.apply(envelope(3, .textDelta(text: "second")))
    #expect(feed.turn("t_1")?.reply.text == "first second")
}

@Test func aHugeReplyFoldsInLinearTime() {
    var feed = Feed()
    for seq in 1...20_000 { feed.apply(envelope(UInt64(seq), .textDelta(text: String(repeating: "word ", count: 20)))) }
    #expect(feed.turn("t_1")?.reply.text.count == 20_000 * 100)
}
