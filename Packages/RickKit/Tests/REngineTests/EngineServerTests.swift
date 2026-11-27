import Darwin
import Foundation
import os
import RChat
import RHome
import RMCP
import RStore
import Testing
@testable import REngine
@testable import REngineWire

private func connect(_ rig: Rig, name: String = "test") async throws -> EngineClient { try await EngineClient.connect(path: rig.path, name: name) }

private func collect(_ stream: EventStream, until done: @Sendable (EventEnvelope) -> Bool) async -> [EventEnvelope] {
    var seen: [EventEnvelope] = []
    do { for try await event in stream.events { seen.append(event); if done(event) { break } } } catch {}
    return seen
}

private func isEnd(_ event: EventEnvelope) -> Bool { if case .turnEnded = event.event { true } else { false } }

private func submit(_ client: EngineClient, _ goal: String, surface: String = "cli:test", unattended: Bool = false) async throws -> TaskID {
    guard case .task(let record) = try await client.request(.run(goal: goal, options: RunOptions(surface: surface, unattended: unattended))) else { throw EngineError(.internalError, "no task") }
    return record.id
}

@Test @MainActor func aTaskRunsWithoutAnyWindowAndEveryClientSeesTheSameEvents() async throws {
    let rig = try Rig()
    rig.script("hello", say("Hello there"))
    let watcher = try await connect(rig), runner = try await connect(rig)
    let all = try await watcher.subscribe(task: nil, since: 0)
    let id = try await submit(runner, "hello")
    let own = try await runner.subscribe(task: id, since: 0)
    let fromTask = await collect(own, until: isEnd), fromAll = await collect(all) { isEnd($0) }
    #expect(fromTask.map(\.seq) == fromAll.map(\.seq))
    #expect(fromTask.contains { if case .textDelta("Hello there") = $0.event { true } else if case .textSnapshot("Hello there") = $0.event { true } else { false } })
    guard case .task(let record) = try await runner.request(.task(id: id)) else { return }
    #expect(record.status == .completed && record.origin == "cli:test")
    await rig.stop()
}

@Test @MainActor func anApprovalFromASecondClientWinsAndALateAnswerIsStale() async throws {
    let rig = try Rig()
    rig.script("move", moveFile)
    let runner = try await connect(rig, name: "runner"), other = try await connect(rig, name: "other")
    let id = try await submit(runner, "move report.pdf")
    let stream = try await runner.subscribe(task: id, since: 0)
    let asked = await collect(stream) { if case .approvalRequested = $0.event { true } else { false } }
    guard case .approvalRequested(let approvalID, _, _, _, let risk, _)? = asked.last?.event else { Issue.record("no approval"); return }
    #expect(risk == .externalEffect)
    guard case .approvals(let pending) = try await other.request(.approvals) else { return }
    #expect(pending.map(\.id) == [approvalID] && pending.first?.taskID == id)
    #expect(try await other.request(.approve(id: approvalID, decision: .allowOnce, surface: "cli:other")) == .answered(accepted: true))
    #expect(try await runner.request(.approve(id: approvalID, decision: .deny, surface: "cli:test")) == .answered(accepted: false))
    let rest = await collect(stream, until: isEnd)
    #expect(rest.contains { if case .approvalResolved(_, .allowOnce, let by) = $0.event { by.rawValue == "cli:\(getpid())" } else { false } })
    guard case .task(let record) = try await runner.request(.task(id: id)) else { return }
    #expect(record.status == .completed)
    await rig.stop()
}

@Test @MainActor func anUnattendedTaskIsDeniedInsteadOfAsked() async throws {
    let rig = try Rig()
    rig.script("move", moveFile)
    let client = try await connect(rig)
    let id = try await submit(client, "move report.pdf", unattended: true)
    let events = await collect(try await client.subscribe(task: id, since: 0), until: isEnd)
    #expect(events.contains { if case .approvalResolved(_, .deny, let by) = $0.event { by == .policy } else { false } })
    #expect(rig.approver.pending.isEmpty)
    await rig.stop()
}

@Test @MainActor func stoppingATaskCancelsItCleanly() async throws {
    let rig = try Rig()
    rig.script("hang", partialThenHang)
    let client = try await connect(rig)
    let id = try await submit(client, "hang")
    let stream = try await client.subscribe(task: id, since: 0)
    _ = await collect(stream) { if case .toolStarted = $0.event { true } else { false } }
    _ = try await client.request(.stop(task: id))
    _ = await collect(stream, until: isEnd)
    guard case .task(let record) = try await client.request(.task(id: id)) else { return }
    #expect(record.status == .cancelled)
    await #expect(throws: EngineError.self) { try await client.request(.stop(task: id)) }
    await rig.stop()
}

@Test @MainActor func aMessageSentToARunningTaskIsAppliedAndRecordedAndASentOneAfterTheEndIsRefused() async throws {
    let rig = try Rig()
    rig.script("steer", applySteer)
    let client = try await connect(rig)
    let id = try await submit(client, "steer me")
    let stream = try await client.subscribe(task: id, since: 0)
    _ = await collect(stream) { if case .toolStarted = $0.event { true } else { false } }
    #expect(try await client.request(.steer(task: id, text: "  use the other folder  ")) == .none)
    let seen = await collect(stream, until: isEnd)
    #expect(seen.contains { if case .steered("use the other folder") = $0.event { true } else { false } })
    #expect(try await rig.store.task(id)?.status == .completed)
    await #expect(throws: EngineError.self) { try await client.request(.steer(task: id, text: "too late")) }
    await rig.stop()
}

@Test @MainActor func aSteerNeedsARunningTaskOfRicksOwnAndRealWords() async throws {
    let rig = try Rig()
    rig.script("hang", partialThenHang)
    let client = try await connect(rig)
    do { _ = try await client.request(.steer(task: "missing", text: "hello")); Issue.record("steered a task that does not exist") }
    catch let error as EngineError { #expect(error.code == .notFound && error.message.contains("not running")) }
    let id = try await submit(client, "hang")
    _ = await collect(try await client.subscribe(task: id, since: 0)) { if case .toolStarted = $0.event { true } else { false } }
    for blank in ["", "  \n "] {
        do { _ = try await client.request(.steer(task: id, text: blank)); Issue.record("took a blank message") }
        catch let error as EngineError { #expect(error.code == .usage) }
    }
    _ = try await client.request(.stop(task: id))
    await rig.stop()
}

@Test @MainActor func aMessageTheTurnNeverReachedIsSaidSoInsteadOfLost() async throws {
    let rig = try Rig()
    rig.script("ignore", ignoreSteer)
    let client = try await connect(rig)
    let id = try await submit(client, "ignore me")
    _ = await collect(try await client.subscribe(task: id, since: 0)) { if case .toolStarted = $0.event { true } else { false } }
    _ = try await client.request(.steer(task: id, text: "and also this"))
    #expect(await waitUntil { (try? await rig.store.task(id))?.status == .completed })
    let notices = try await rig.store.events(of: id, limit: 100).events.compactMap { if case .notice(let text) = $0.event { text } else { nil } }
    #expect(notices.contains { $0.contains("Not applied") && $0.contains("and also this") })
    await rig.stop()
}

@Test @MainActor func aTaskThatCompletedOrFailedHardIsOfferedForSkillReviewButNotOneThatWasStopped() async throws {
    let offered = OSAllocatedUnfairLock(initialState: [SkillReview.Turn]())
    let rig = try Rig(adjust: { host in
        let inner = host.prepare
        host.prepare = { job in
            var turn = try await inner(job)
            turn.reviewed = { review in offered.withLock { $0.append(review) } }
            return turn
        }
    })
    rig.script("tidy", { _, _, c in
        c.yield(.toolStep(.started(id: "1", name: "files", argument: "list Rick/")))
        c.yield(.toolStep(.finished(id: "1", status: .done, result: "3 items", duration: 0.01)))
        c.yield(.textSnapshot("Tidied.")); c.yield(.stop(.endTurn))
    })
    rig.script("break", { _, _, _ in throw ChatError.invalidRequest("boom") })
    rig.script("hang", partialThenHang)
    let client = try await connect(rig)
    for goal in ["tidy the desk", "break it"] {
        let id = try await submit(client, goal)
        _ = await collect(try await client.subscribe(task: id, since: 0), until: isEnd)
    }
    let hanging = try await submit(client, "hang")
    _ = await collect(try await client.subscribe(task: hanging, since: 0)) { if case .toolStarted = $0.event { true } else { false } }
    _ = try await client.request(.stop(task: hanging))
    #expect(await waitUntil { (try? await rig.store.task(hanging))?.status == .cancelled })
    let seen = offered.withLock { $0 }
    #expect(seen.map(\.request) == ["tidy the desk", "break it"] && seen[0].end == .complete && { if case .failed = seen[1].end { true } else { false } }())
    #expect(seen[0].reply == "Tidied." && seen[0].steps.map(\.name) == ["files"] && seen[0].steps.map(\.status) == [.done])
    await rig.stop()
}

@Test @MainActor func aBackgroundTasksBriefIsNeverOfferedForSkillReview() async throws {
    let offered = OSAllocatedUnfairLock(initialState: [SkillReview.Turn]())
    let rig = try Rig(adjust: { host in
        let inner = host.prepare
        host.prepare = { job in
            var turn = try await inner(job)
            turn.reviewed = { review in offered.withLock { $0.append(review) } }
            return turn
        }
    })
    rig.script("tidy", { _, _, c in
        c.yield(.toolStep(.started(id: "1", name: "files", argument: "list Rick/")))
        c.yield(.toolStep(.finished(id: "1", status: .done, result: "3 items", duration: 0.01)))
        c.yield(.textSnapshot("Tidied.")); c.yield(.stop(.endTurn))
    })
    let record = try await rig.engine.startBackground(BackgroundJob(brief: "tidy the desk", userWords: "tidy my desk"))
    #expect(await waitUntil { (try? await rig.store.task(record.id))?.status == .completed })
    #expect(offered.withLock { $0.isEmpty })
    await rig.stop()
}

@Test @MainActor func aTaskShowsNeedsApprovalWhileItWaitsAndRunsAgainAfterTheAnswer() async throws {
    let rig = try Rig()
    rig.script("move", moveFile)
    let client = try await connect(rig)
    let id = try await submit(client, "move report.pdf")
    #expect(await waitUntil { (try? await rig.store.task(id))?.status == .needsApproval })
    guard case .tasks(let listed) = try await client.request(.tasks(limit: 5)) else { return }
    #expect(listed.first { $0.id == id }?.status == .needsApproval)
    let card = rig.approver.pending[0].id
    _ = try await client.request(.approve(id: card, decision: .allowOnce, surface: "cli:test"))
    #expect(await waitUntil { (try? await rig.store.task(id))?.status == .completed })
    let changes = try await rig.store.events(of: id, limit: 100).events.compactMap { if case .taskStatus(let status, _) = $0.event { status } else { nil } }
    #expect(changes == [.running, .needsApproval, .running, .completed])
    await rig.stop()
}

@Test @MainActor func resumingBySeqReplaysNothingTwiceAndMissesNothing() async throws {
    let rig = try Rig()
    rig.script("move", moveFile)
    let client = try await connect(rig)
    let id = try await submit(client, "move report.pdf")
    let first = await collect(try await client.subscribe(task: id, since: 0)) { if case .approvalRequested = $0.event { true } else { false } }
    client.close()
    let again = try await connect(rig)
    guard case .approvals(let pending) = try await again.request(.approvals), let approval = pending.first else { Issue.record("none pending"); return }
    _ = try await again.request(.approve(id: approval.id, decision: .allowOnce, surface: "cli:b"))
    let rest = await collect(try await again.subscribe(task: id, since: first.last!.seq), until: isEnd)
    let whole = await collect(try await again.subscribe(task: id, since: 0), until: isEnd)
    #expect(first.map(\.seq) + rest.map(\.seq) == whole.map(\.seq))
    await rig.stop()
}

@Test @MainActor func aClientThatNeverReadsIsDisconnectedAndCanResumeBySeq() async throws {
    let rig = try Rig()
    let (fd, failure) = try Posix.connect(rig.path)
    #expect(failure == nil)
    for line in [try Frame.hello(proto: 1, client: "slow").line(), try Frame.request(id: 1, op: .subscribe(task: nil, since: 0)).line()] { _ = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, line.count) } }
    var spy: EngineClient? = try await connect(rig)
    let id = try await submit(spy!, "hello")
    let big = String(repeating: "x", count: 64 * 1024)
    for index in 0..<400 { _ = try await rig.store.update(id) { _ in [.notice(text: big + "\(index)")] } }
    // The engine gave up on the unread socket, so draining it reaches end of stream.
    #expect(await waitUntil(.seconds(20)) { drained(fd) })
    Darwin.close(fd)
    spy?.close(); spy = nil
    let fresh = try await connect(rig)
    guard case .task(let record) = try await fresh.request(.task(id: id)) else { return }
    let tail = await collect(try await fresh.subscribe(task: id, since: record.lastSeq - 2)) { $0.seq == record.lastSeq }
    #expect(tail.map(\.seq) == [record.lastSeq - 1, record.lastSeq])
    await rig.stop()
}

@Test @MainActor func aQueuedRerunStartsOnLaunchButAnEffectThatHappenedNeverRepeats() async throws {
    let rig = try Rig(start: false)
    rig.script("Check the calendar", say("Rerun done"))
    let safe = try await rig.store.create(TaskRecord(origin: "cli:t1", goal: "Check the calendar"), events: [.taskCreated(goal: "Check the calendar", origin: "cli:t1")])
    let acted = try await rig.store.create(TaskRecord(id: "acted", origin: "cli:t2", goal: "Move the file", outwardAt: .now), events: [.taskCreated(goal: "Move the file", origin: "cli:t2")])
    let chat = try await rig.store.create(TaskRecord(origin: TaskRecord.chatOrigin, goal: "Hello"), events: [.taskCreated(goal: "Hello", origin: "chat")])
    let phone = try await rig.store.create(TaskRecord(origin: TaskRecord.telegramOrigin, goal: "Hi"), events: [.taskCreated(goal: "Hi", origin: TaskRecord.telegramOrigin)])
    try await rig.store.recoverInterrupted()
    #expect(try await rig.store.task(safe.id)?.status == .queued)
    #expect(try await rig.store.task(acted.id)?.status == .failed)
    await rig.engine.resumeQueued()
    #expect(await waitUntil { (try? await rig.store.task(safe.id))?.status == .completed })
    #expect(try await rig.store.task(acted.id)?.status == .failed)
    #expect(try await rig.store.task(chat.id)?.status == .queued)
    #expect(try await rig.store.task(phone.id)?.status == .queued)
    #expect(rig.book.prompts.count == 1 && rig.book.prompts[0].contains("Check the calendar") && rig.book.prompts[0].contains("Resuming"))
    #expect(try await rig.store.task(safe.id)?.restarts == 1)
    await rig.stop()
}

@Test @MainActor func resumingATaskTellsTheModelWhatAlreadyRan() async throws {
    let rig = try Rig()
    let record = try await rig.store.create(TaskRecord(origin: "cli:t", goal: "Tidy Downloads", status: .failed, outcome: .interrupted, outwardAt: .now), events: [
        .taskCreated(goal: "Tidy Downloads", origin: "cli:t"),
        .toolStarted(name: "files.move", id: "1"), .toolFinished(name: "files.move", id: "1", status: .done)])
    let client = try await connect(rig)
    _ = try await client.request(.resume(task: record.id, surface: "cli:t"))
    #expect(await waitUntil { (try? await rig.store.task(record.id))?.status == .completed })
    #expect(rig.book.prompts.first?.contains("Already done, do not repeat: files.move") == true)
    await #expect(throws: EngineError.self) { try await client.request(.resume(task: record.id, surface: "cli")) }
    await rig.stop()
}

@Test @MainActor func chatAndTelegramTurnsStayOutOfTheTaskListAndAreNeverRerunHeadless() async throws {
    let rig = try Rig()
    let chat = try await rig.store.create(TaskRecord(origin: TaskRecord.chatOrigin, goal: "Hello", status: .failed, outcome: .interrupted), events: [.taskCreated(goal: "Hello", origin: TaskRecord.chatOrigin)])
    let phone = try await rig.store.create(TaskRecord(origin: TaskRecord.telegramOrigin, goal: "Hi", status: .failed, outcome: .interrupted), events: [.taskCreated(goal: "Hi", origin: TaskRecord.telegramOrigin)])
    let client = try await connect(rig)
    guard case .tasks(let listed) = try await client.request(.tasks(limit: 10)) else { Issue.record("Expected a task list"); return }
    #expect(!listed.contains { $0.id == chat.id || $0.id == phone.id })
    for id in [chat.id, phone.id] { await #expect(throws: EngineError.self) { try await client.request(.resume(task: id, surface: "cli:t")) } }
    #expect(rig.book.prompts.isEmpty)
    #expect(try await rig.store.task(phone.id)?.status == .failed)
    await rig.stop()
}

@Test @MainActor func quittingLeavesRunningTasksRunningSoTheyResumeNextLaunch() async throws {
    let rig = try Rig()
    rig.script("hang", { _, _, c in c.yield(.textSnapshot("partial")); try await Task.sleep(for: .seconds(60)) })
    let client = try await connect(rig)
    let id = try await submit(client, "hang")
    #expect(await waitUntil { await rig.engine.info().running == 1 })
    await rig.engine.shutdown()
    #expect(try await rig.store.task(id)?.status == .running)
    try await rig.store.recoverInterrupted()
    #expect(try await rig.store.task(id)?.status == .queued)
    await rig.stop()
}

@Test @MainActor func aModelThatCannotStartFailsTheTaskWithAnUnavailableMarker() async throws {
    let rig = try Rig(unavailable: true)
    let client = try await connect(rig)
    let id = try await submit(client, "hello")
    let events = await collect(try await client.subscribe(task: id, since: 0), until: isEnd)
    #expect(events.contains { if case .failed(let message) = $0.event { message.hasPrefix(Engine.modelUnavailablePrefix) } else { false } })
    await rig.stop()
}

@Test @MainActor func aToolCallRunsAsATaskThroughTheSameStream() async throws {
    let rig = try Rig()
    let client = try await connect(rig)
    guard case .named(let tools) = try await client.request(.tools) else { return }
    #expect(tools.map(\.name) == ["echo"])
    guard case .task(let record) = try await client.request(.toolCall(name: "echo", json: #"{"text":"hi"}"#, surface: "cli:t")) else { return }
    let events = await collect(try await client.subscribe(task: record.id, since: 0), until: isEnd)
    #expect(events.contains { if case .toolFinished("echo", _, .done?, "echo: hi"?, _) = $0.event { true } else { false } })
    await #expect(throws: EngineError.self) { try await client.request(.toolCall(name: "nope", json: "{}", surface: "cli")) }
    await rig.stop()
}

@Test @MainActor func garbageAndOverlongLinesCloseTheConnectionWithoutHarmingTheEngine() async throws {
    let rig = try Rig()
    let (fd, _) = try Posix.connect(rig.path)
    let junk = Data("not json\n".utf8)
    _ = junk.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, junk.count) }
    #expect(await waitUntil { drained(fd) })
    Darwin.close(fd)
    let client = try await connect(rig)
    #expect(client.info.pid == ProcessInfo.processInfo.processIdentifier)
    await rig.stop()
}

@Test @MainActor func aNoticeFromTheModelIsStoredWithTheTaskSoALaterReaderSeesIt() async throws {
    let rig = try Rig()
    rig.script("noted") { _, _, continuation in
        continuation.yield(.notice("Answered by test-model (test)."))
        continuation.yield(.textSnapshot("done"))
        continuation.yield(.stop(.endTurn))
    }
    let client = try await connect(rig)
    let id = try await submit(client, "noted")
    let seen = await collect(try await client.subscribe(task: id, since: 0), until: isEnd)
    #expect(seen.contains { if case .notice("Answered by test-model (test).") = $0.event { true } else { false } })
    await rig.stop()
}

@Test @MainActor func theEngineNamesWhoAnsweredFromTheConnectionNotFromWhatTheClientClaims() async throws {
    let rig = try Rig()
    rig.script("move", moveFile)
    let runner = try await connect(rig), forger = try await connect(rig)
    let id = try await submit(runner, "move report.pdf", surface: "notch")
    guard case .task(let record) = try await runner.request(.task(id: id)) else { return }
    #expect(record.origin == "cli:pid\(getpid())")
    let stream = try await runner.subscribe(task: id, since: 0)
    let asked = await collect(stream) { if case .approvalRequested = $0.event { true } else { false } }
    guard case .approvalRequested(let approvalID, _, _, _, _, _)? = asked.last?.event else { Issue.record("no approval"); return }
    _ = try await forger.request(.approve(id: approvalID, decision: .allowOnce, surface: "notch"))
    let rest = await collect(stream, until: isEnd)
    #expect(rest.contains { if case .approvalResolved(_, .allowOnce, let by) = $0.event { by.rawValue == "cli:\(getpid())" } else { false } })
    await rig.stop()
}

@Test @MainActor func aScriptCannotAllowAnApprovalUnlessTheSettingIsOnButCanAlwaysDeny() async throws {
    for allowed in [false, true] {
        let rig = try Rig(scripts: allowed)
        rig.script("move", moveFile)
        let client = try await connect(rig)
        let id = try await submit(client, "move report.pdf")
        #expect(await waitUntil { await rig.approver.pending.count == 1 })
        let card = rig.approver.pending[0].id
        do {
            _ = try await client.request(.approve(id: card, decision: .allowOnce, surface: "cli:x", human: false))
            #expect(allowed)
        } catch let error as EngineError { #expect(!allowed && error.message.contains("Allow scripts to answer approvals")) }
        if !allowed {
            #expect(rig.approver.pending.count == 1)
            #expect(try await client.request(.approve(id: card, decision: .deny, surface: "cli:x", human: false)) == .answered(accepted: true))
        }
        #expect(await waitUntil { (try? await rig.store.task(id))?.status.isWorking == false })
        let events = try await rig.store.events(of: id, limit: 100).events.map(\.event)
        #expect(events.contains { if case .approvalResolved(_, let decision, let by) = $0 { decision == (allowed ? .allowOnce : .deny) && by.rawValue == "script:\(getpid())" } else { false } })
        await rig.stop()
    }
}
