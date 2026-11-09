@testable import Rick
import Foundation
import RChat
import RHome
import REngine
import RStore
import RTimeline
import XCTest

@MainActor
final class FollowUpsTests: XCTestCase {
    /// A Wednesday evening; tomorrow 9:00 is 2026-11-05T09:00Z.
    nonisolated private static let now = try! Date("2026-11-04T18:00:00Z", strategy: .iso8601)
    nonisolated private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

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
        var scheduled: Box<String>
        var whens: Box<Date>
    }

    @MainActor final class Box<T> {
        var values: [T] = []
    }

    private func rig(_ center: ProactiveCenter, on: Bool = true) throws -> Rig {
        let tasks = TaskStore(database: try .inMemory())
        let (opened, scheduled, whens) = (Box<FollowUps.Target>(), Box<String>(), Box<Date>())
        let followUps = FollowUps(center: center, tasks: tasks, isOn: { on }, schedule: { goal, note, when in scheduled.values.append(goal + "|" + note); whens.values.append(when) },
                                  open: { opened.values.append($0) }, now: { Self.now }, calendar: { Self.calendar })
        return Rig(followUps: followUps, tasks: tasks, opened: opened, scheduled: scheduled, whens: whens)
    }

    private func loop(_ text: String = "waiting for Sam's reply about the contract", kind: DigestItem.Kind = .openLoop, confidence: Double = 0.8) -> DigestItem {
        DigestItem(id: "loop-1", kind: kind, text: text, quote: text, confidence: confidence, segmentID: 1, frameID: 5, bundleID: "com.example.mail", appName: "Mail", time: Self.now)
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
        rig.followUps.start(items: nil)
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

    // MARK: Waiting on someone

    func testAnOpenLoopAboutWaitingBecomesAQuietOfferToCheckTomorrowAtNine() throws {
        let (s, goal, note, when) = try XCTUnwrap(FollowUps.offer(for: loop(), now: Self.now, calendar: Self.calendar))
        XCTAssertEqual(s.kind, .followUp)
        XCTAssertEqual(s.audience, .fyi)
        XCTAssertEqual(s.urgency, .low)
        XCTAssertEqual(s.title, "Want me to check on this tomorrow?")
        XCTAssertEqual(s.detail, "Mail: waiting for Sam's reply about the contract")
        XCTAssertEqual(s.links.frameId, "5")
        XCTAssertEqual(s.id, "follow-up.loop.loop-1")
        XCTAssertLessThanOrEqual(try XCTUnwrap(s.expires).timeIntervalSince(Self.now), FollowUps.offerLifetime)
        XCTAssertEqual(when, try Date("2026-11-05T09:00:00Z", strategy: .iso8601))
        XCTAssertTrue(goal.hasPrefix("Follow up:") && note.contains("waiting for Sam's reply"))
    }

    func testOtherItemsAreNotOffered() {
        XCTAssertNil(FollowUps.offer(for: loop("Meeting moved to 3pm"), now: Self.now, calendar: Self.calendar), "not waiting on anyone")
        XCTAssertNil(FollowUps.offer(for: loop(kind: .promise), now: Self.now, calendar: Self.calendar))
        XCTAssertNil(FollowUps.offer(for: loop(confidence: 0.5), now: Self.now, calendar: Self.calendar))
    }

    func testYesSchedulesTheFollowUpAndOnlyOnceForTheSameItem() async throws {
        let center = center(), rig = try rig(center)
        rig.followUps.consider([loop(), loop()])
        let held = try XCTUnwrap(center.briefQueue.first, "fyi goes to the brief, not a pill")
        XCTAssertEqual(center.briefQueue.count, 1)
        await center.perform("yes", on: held.id)
        XCTAssertEqual(rig.scheduled.values.count, 1)
        XCTAssertTrue(rig.scheduled.values[0].contains("Follow up: waiting for Sam's reply"))
        XCTAssertEqual(rig.whens.values, [try Date("2026-11-05T09:00:00Z", strategy: .iso8601)])
    }

    func testTheFollowUpsSwitchAndTheWatchersGateKeepOffersQuiet() async throws {
        var settings = ProactiveSettings()
        settings.followUps = false
        let off = center(settings), a = try rig(off)
        a.followUps.consider([loop()])
        XCTAssertTrue(off.briefQueue.isEmpty)
        XCTAssertEqual(off.history.last?.reason, "source")
        let gate = center(), b = try rig(gate, on: false)
        b.followUps.consider([loop()])
        XCTAssertTrue(gate.history.isEmpty)
    }

    // MARK: Parking

    func testParkingMakesAWaitingTaskWithAFollowUpThatContinuesIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-followups-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        let when = Date().addingTimeInterval(3_600)
        try await FollowUps.park(goal: "Follow up: Sam's reply", note: "Check whether this has been answered yet: Sam's reply", when: when, core: core)
        let waits = try await core.waitStore.list().filter { $0.state == .pending }
        let wait = try XCTUnwrap(waits.first)
        XCTAssertTrue(wait.summary.hasPrefix(ScheduleService.followUpSummary))
        let found = try await core.taskStore.task(wait.taskID)
        let task = try XCTUnwrap(found)
        XCTAssertEqual(task.status, .waiting)
        XCTAssertEqual(task.origin, TaskRecord.backgroundOrigin, "a background task: its approvals and Sentinel rules apply")
        let tooFar = Date().addingTimeInterval(400 * 86_400)
        do { try await FollowUps.park(goal: "g", note: "n", when: tooFar, core: core); XCTFail("more than a year away is refused") } catch {}
        let cancelled = try await core.taskStore.recent(limit: 10).filter { $0.status == .cancelled }
        XCTAssertEqual(cancelled.count, 1, "a task that could not be given its follow-up does not wait for good")
    }
}
