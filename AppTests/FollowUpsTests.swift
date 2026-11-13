@testable import Rick
import Foundation
import RChat
import RHome
import REngine
import RStore
import XCTest

@MainActor
final class FollowUpsTests: XCTestCase {
    /// A Wednesday evening; tomorrow 9:00 is 2026-11-05T09:00Z.
    nonisolated private static let now = try! Date("2026-11-04T18:00:00Z", strategy: .iso8601)

    private final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private func center(_ settings: ProactiveSettings = ProactiveSettings()) -> ProactiveCenter {
        var environment = ProactiveEnvironment()
        let clock = Clock(Self.now)
        environment.now = { clock.now }
        let center = ProactiveCenter(home: nil, settings: { settings }, environment: environment)
        clock.now = Self.now.addingTimeInterval(130)
        return center
    }

    private struct Rig {
        var followUps: FollowUps
        var tasks: TaskStore
        var opened: Box<FollowUps.Target>
    }

    @MainActor final class Box<T> {
        var values: [T] = []
    }

    private func rig(_ center: ProactiveCenter) throws -> Rig {
        let tasks = TaskStore(database: try .inMemory())
        let opened = Box<FollowUps.Target>()
        let followUps = FollowUps(center: center, tasks: tasks,
                                  open: { opened.values.append($0) }, now: { Self.now })
        return Rig(followUps: followUps, tasks: tasks, opened: opened)
    }

    /// A task that ended its turn with `report`, as the engine writes it.
    private func finish(_ rig: Rig, _ id: TaskID, report: String, status: TaskStatus = .completed) async throws -> EventEnvelope {
        _ = try await rig.tasks.create(TaskRecord(id: id, origin: TaskRecord.backgroundOrigin, goal: "Follow up", status: .running), events: [])
        _ = try await rig.tasks.update(id) { record in
            record.status = status; record.report = report
            return []
        }
        return EventEnvelope(seq: 1, taskID: id, turnID: nil, event: .turnEnded(status: status, outcome: status == .completed ? .completed : .failed))
    }

    // MARK: A follow-up comes due

    func testAFollowUpThatFoundNothingEndsWithADraftOfferThatYesOpensInTheComposer() async throws {
        let center = center(), rig = try rig(center)
        rig.followUps.expect(task: "t1", note: "check if Sam replied")
        let envelope = try await finish(rig, "t1", report: "Sam hasn't replied.\nDraft: Hi Sam, any news on the contract?")
        await rig.followUps.apply(envelope)
        let shown = try XCTUnwrap(center.current)
        XCTAssertEqual(shown.kind, .followUp)
        XCTAssertEqual(shown.title, "Sam hasn't replied. Draft a nudge?")
        XCTAssertEqual(shown.detail, "Your follow-up: check if Sam replied")
        XCTAssertEqual(shown.links.taskId, "t1")
        XCTAssertEqual(shown.primary?.id, "yes")
        XCTAssertEqual(shown.actions.count, 1, "Yes is the only button of its own; Not now and Never come from the engine")
        await center.perform("yes", on: shown.id)
        XCTAssertEqual(rig.opened.values, [.composer("Tidy this nudge so I can send it: Hi Sam, any news on the contract?")], "a draft for the person to send, never sent")
    }

    func testAnAddressInPlayOpensMailsComposeWindowWithTheDraftAsTheBody() async throws {
        let center = center(), rig = try rig(center)
        rig.followUps.expect(task: "t2", note: "check if sam@example.com replied")
        await rig.followUps.apply(try await finish(rig, "t2", report: "No reply yet.\nDraft: Hi Sam, checking in & thanks"))
        await center.perform("yes", on: try XCTUnwrap(center.current).id)
        guard case .mail(let url)? = rig.opened.values.first else { return XCTFail("expected Mail") }
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.scheme, "mailto")
        XCTAssertEqual(parts.path, "sam@example.com")
        XCTAssertEqual(parts.queryItems?.first { $0.name == "body" }?.value, "Hi Sam, checking in & thanks")
        XCTAssertFalse(url.absoluteString.contains(" "), "a valid link")
    }

    func testNothingIsOfferedWhenThereIsNoDraftTheTurnFailedOrTheTaskWasNotAFollowUp() async throws {
        let center = center(), rig = try rig(center)
        rig.followUps.expect(task: "a", note: "n")
        await rig.followUps.apply(try await finish(rig, "a", report: "Sam replied this morning."))
        rig.followUps.expect(task: "b", note: "n")
        await rig.followUps.apply(try await finish(rig, "b", report: "Draft: hello", status: .failed))
        await rig.followUps.apply(try await finish(rig, "c", report: "Draft: hello"))
        XCTAssertNil(center.current)
        XCTAssertTrue(center.history.isEmpty)
    }

    func testAFollowUpOnlyOffersOnceAndTheFollowUpsSwitchSilencesIt() async throws {
        var settings = ProactiveSettings()
        settings.followUps = false
        let off = center(settings), rig = try rig(off)
        rig.followUps.expect(task: "t3", note: "n")
        await rig.followUps.apply(try await finish(rig, "t3", report: "Nothing.\nDraft: ping"))
        XCTAssertNil(off.current)
        XCTAssertEqual(off.history.last?.reason, "source")
    }

    func testTheResumedTaskIsToldToNeverSend() {
        XCTAssertTrue(FollowUpReply.instruction.contains("Never send or post anything yourself"))
    }

    func testTheTaskEventsReachTheWatcherThroughTheStore() async throws {
        let center = center(), rig = try rig(center)
        rig.followUps.expect(task: "t4", note: "check")
        rig.followUps.start()
        _ = try await rig.tasks.create(TaskRecord(id: "t4", origin: TaskRecord.backgroundOrigin, goal: "Follow up", status: .running), events: [.taskCreated(goal: "Follow up", origin: TaskRecord.backgroundOrigin)])
        try await Task.sleep(for: .milliseconds(100))
        _ = try await rig.tasks.update("t4") { record in
            record.status = .completed; record.outcome = .completed; record.report = "Still nothing.\nDraft: ping"
            return [.turnEnded(status: .completed, outcome: .completed)]
        }
        var seen = false
        for _ in 0..<300 where !seen { seen = center.current != nil; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(seen)
        XCTAssertEqual(center.current?.title, "Still nothing. Draft a nudge?")
        rig.followUps.stop()
    }
}
