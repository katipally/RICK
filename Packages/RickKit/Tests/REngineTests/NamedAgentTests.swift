import Foundation
import os
import RChat
import RHome
import RStore
import Testing
@testable import REngine

private let start = try! Date("2026-11-02T07:59:00Z", strategy: .iso8601)

private final class Roles: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [String?]())
    var all: [String?] { state.withLock { $0 } }
    func add(_ role: String?) { state.withLock { $0.append(role) } }
}

@MainActor private func longJobRig(_ time: TestTime) throws -> Rig {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rk" + UUID().uuidString.prefix(6), isDirectory: true)
    return try Rig(root: root, time: time, adjust: { $0.home = RickHome(root: root) })
}

@Test @MainActor func aLongJobStopsAtItsCeilingWithWorkLeft() async throws {
    let time = TestTime(start), rig = try longJobRig(time)
    rig.script("Sort the archive") { _, _, c in time.advance(120); c.yield(.textSnapshot("Half done.\n- [x] a\n- [ ] b")); c.yield(.stop(.endTurn)) }
    let record = try await rig.engine.startBackground(BackgroundJob(brief: "Sort the archive", userWords: "", longJob: true, minutes: 1))
    #expect(await waitUntil { (try? await rig.store.task(record.id))?.status == .completed })
    let folder = JobFolder(home: rig.home, taskID: record.id)
    #expect(folder.job?.finished == true && folder.job?.turns == 1)
    #expect(folder.latestProgress.contains("- [ ] b"))
    await rig.stop()
}

@Test @MainActor func aLongJobInterruptedByARestartResumesFromItsNotesAndKeepsItsGoal() async throws {
    let time = TestTime(start), rig = try longJobRig(time), prompts = Roles()
    let record = try await rig.store.create(TaskRecord(origin: TaskRecord.backgroundOrigin, goal: "Sort the archive"), events: [.taskCreated(goal: "Sort the archive", origin: TaskRecord.backgroundOrigin)])
    let folder = JobFolder(home: rig.home, taskID: record.id)
    try folder.begin(goal: "Sort the archive", job: LongJob(taskID: record.id, startedAt: start, minutes: 30))
    try folder.append("- [x] a\n- [ ] b", turn: 1, at: start)
    try await rig.store.recoverInterrupted()
    rig.script("Sort the archive") { job, _, c in prompts.add(job.prompt); c.yield(.textSnapshot("All done.\n- [x] b")); c.yield(.stop(.endTurn)) }
    await rig.engine.resumeQueued()
    #expect(await waitUntil { (try? await rig.store.task(record.id))?.status == .completed })
    #expect(prompts.all.count == 1 && prompts.all[0]?.contains("Resuming") == true)
    #expect(folder.goal == "Sort the archive")
    await rig.stop()
}

private final class Seen: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [(conversation: String?, history: [NeutralMessage])]())
    var all: [(conversation: String?, history: [NeutralMessage])] { state.withLock { $0 } }
    func add(_ job: TurnJob) { state.withLock { $0.append((job.conversation, job.history)) } }
}

/// The profile list is process-wide, so tests that publish into it run one at a time.
@Suite(.serialized) struct AgentThreadTests {
    @Test @MainActor func aRoutineRunsAsTheAgentThatNamesIt() async throws {
        let time = TestTime(start), roles = Roles(), rig = try longJobRig(time)
        _ = await rig.engine.makeScheduler()
        let file = AgentProfiles.open(home: rig.home)
        guard case .routine(let routine) = try await rig.engine.perform(.routineAdd(RoutineDraft(name: "Morning", prompt: "Read my calendar", schedule: .daily(hour: 8, minute: 0, weekdays: []), zone: "UTC", missed: .run, check: nil))) else { throw EngineError(.internalError, "no routine") }
        try AgentProfiles.update(file) { list in
            try AgentProfiles.add(&list, name: "Scout", baseRoleID: "research", prompt: "", toolAllowlist: [], home: rig.home)
            try AgentProfiles.edit(&list, "scout", routineID: routine.id)
        }
        rig.script("This is a scheduled routine") { job, _, c in roles.add(job.role); c.yield(.textSnapshot("Done.")); c.yield(.stop(.endTurn)) }
        _ = try await rig.engine.perform(.routineRun(id: routine.id))
        #expect(await waitUntil { !roles.all.isEmpty })
        #expect(roles.all == [AgentProfiles.namespace(of: "scout")])
        try AgentProfiles.update(file) { _ = try AgentProfiles.remove(&$0, "scout") }
        await rig.stop()
    }

    @Test @MainActor func anAgentTaskJoinsItsThreadAndSeesTheChatItStartedFrom() async throws {
        let time = TestTime(start), rig = try longJobRig(time), seen = Seen()
        let file = AgentProfiles.open(home: rig.home)
        try AgentProfiles.update(file) { try AgentProfiles.add(&$0, name: "Joiner", baseRoleID: "research", prompt: "", toolAllowlist: [], home: rig.home) }
        let thread = try await rig.host.sessions!.agentThread(id: "joiner")
        _ = try await rig.host.sessions!.append(role: .user, content: [.text("earlier in thread")], status: .complete, to: thread)
        rig.script("Find the file") { job, _, c in seen.add(job); c.yield(.textSnapshot("Found.")); c.yield(.stop(.endTurn)) }
        let record = try await rig.engine.startBackground(BackgroundJob(brief: "Find the file", userWords: "", history: [.user("from the chat")], agentName: "joiner"))
        #expect(await waitUntil { (try? await rig.store.task(record.id))?.status == .completed })
        #expect(seen.all.count == 1 && seen.all[0].conversation == thread)
        #expect(seen.all[0].history.map(\.plainText) == ["earlier in thread", "from the chat"])
        #expect(await rig.host.sessions!.messages(inSegment: thread).filter { $0.role == .user }.count == 2)
        try AgentProfiles.update(file) { _ = try AgentProfiles.remove(&$0, "joiner") }
        await rig.stop()
    }

    @Test @MainActor func aChainedLongJobTurnAddsNoSecondUserMessageToTheThread() async throws {
        let time = TestTime(start), rig = try longJobRig(time), turns = Roles()
        let file = AgentProfiles.open(home: rig.home)
        try AgentProfiles.update(file) { try AgentProfiles.add(&$0, name: "Chainer", baseRoleID: "research", prompt: "", toolAllowlist: [], home: rig.home) }
        let thread = try await rig.host.sessions!.agentThread(id: "chainer")
        rig.script("Sort the archive") { job, _, c in
            turns.add(job.prompt)
            c.yield(.textSnapshot(turns.all.count == 1 ? "Half done.\n- [x] a\n- [ ] b" : "All done.\n- [x] b")); c.yield(.stop(.endTurn))
        }
        let record = try await rig.engine.startBackground(BackgroundJob(brief: "Sort the archive", userWords: "", agentName: "chainer", longJob: true, minutes: 30))
        #expect(await waitUntil { (try? await rig.store.task(record.id))?.status == .completed })
        #expect(turns.all.count == 2)
        let messages = await rig.host.sessions!.messages(inSegment: thread)
        #expect(messages.filter { $0.role == .user }.count == 1 && messages.filter { $0.role == .assistant }.count == 2)
        try AgentProfiles.update(file) { _ = try AgentProfiles.remove(&$0, "chainer") }
        await rig.stop()
    }

    @Test @MainActor func aTaskThatRanBesideAReplyIsAppendedAfterItInTheThread() async throws {
        let time = TestTime(start), rig = try longJobRig(time), (gate, release) = AsyncStream<Void>.makeStream(), running = Roles()
        let file = AgentProfiles.open(home: rig.home)
        try AgentProfiles.update(file) { try AgentProfiles.add(&$0, name: "Busy", baseRoleID: "research", prompt: "", toolAllowlist: [], home: rig.home) }
        let thread = try await rig.host.sessions!.agentThread(id: "busy")
        rig.script("First job") { _, _, c in
            running.add("first")
            for await _ in gate { break }
            c.yield(.textSnapshot("First done.")); c.yield(.stop(.endTurn))
        }
        rig.script("Second job") { _, _, c in c.yield(.textSnapshot("Second done.")); c.yield(.stop(.endTurn)) }
        let first = try await rig.engine.startBackground(BackgroundJob(brief: "First job", userWords: "", agentName: "busy"))
        #expect(await waitUntil { !running.all.isEmpty })
        let second = try await rig.engine.startBackground(BackgroundJob(brief: "Second job", userWords: "", agentName: "busy"))
        #expect(await waitUntil { (try? await rig.store.task(second.id))?.status == .completed })
        #expect(await rig.host.sessions!.messages(inSegment: thread).count == 2)
        release.yield()
        #expect(await waitUntil { (try? await rig.store.task(first.id))?.status == .completed })
        #expect(await waitUntil { await rig.host.sessions!.messages(inSegment: thread).count == 4 })
        let texts = await rig.host.sessions!.messages(inSegment: thread).map(\.content).map { $0.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined() }
        #expect(texts == [QuotedText.marker + "First job", "First done.", QuotedText.marker + "Second job", "Second done."])
        try AgentProfiles.update(file) { _ = try AgentProfiles.remove(&$0, "busy") }
        await rig.stop()
    }
}
