import Foundation
import RHome
import Testing
@testable import RChat

@Test func nothingOutwardRerunsOnceThenFailsAndOutwardNeverReruns() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = try await openJournal(in: root)
    let quiet = try await journal.start(goal: "Read one document")
    try await journal.beginTool(id: quiet.id, name: "computer.inspect", risk: .read, progress: "Starting computer.inspect.")
    let acted = try await journal.start(goal: "Create one fixture document")
    try await journal.beginTool(id: acted.id, name: "computer.press", risk: .externalEffect, progress: "Starting computer.press; may have partially completed.")
    let idle = try await journal.start(goal: "Just started")

    let reopened = try await openJournal(in: root)
    try await reopened.recoverInterrupted()
    let rerun = try await reopened.read(quiet.id)
    #expect(rerun.status == .queued && rerun.restarts == 1 && rerun.pendingTool == nil)
    #expect(try await reopened.read(idle.id).status == .queued)
    let failed = try await reopened.read(acted.id)
    #expect(failed.status == .failed && failed.outcome == .interrupted && failed.progress.contains("Observe"))

    let rerunning = try await reopened.start(goal: "Replace the goal with something else", resuming: quiet.id)
    #expect(rerunning.goal == quiet.goal && rerunning.attempts == 2 && rerunning.status == .running && rerunning.restarts == 1)
    try await reopened.recoverInterrupted()
    let again = try await reopened.read(quiet.id)
    #expect(again.status == .failed && again.outcome == .interrupted)

    try await reopened.finish(id: acted.id, outcome: .completed, report: "ignored: not running")
    #expect(try await reopened.read(acted.id).status == .failed)
    let manual = try await reopened.start(goal: "", resuming: acted.id)
    #expect(manual.restarts == 0 && manual.outwardAt == nil)
    try await reopened.finish(id: acted.id, outcome: .completed, report: "Fixture contains the requested text.", verification: AgentTaskVerification(satisfied: true, evidence: "Live fixture predicate", checkedAt: .now))
    do { _ = try await reopened.start(goal: "Replay", resuming: acted.id); Issue.record("Completed tasks cannot replay") }
    catch { #expect(error.localizedDescription.contains("already running or completed")) }
    let listed = try await reopened.list()
    #expect(listed.count == 3 && listed.contains { $0.report.contains("requested text") })
}

@Test func legacyImportRejectsTraversalSymlinksAndMismatchedIdentityAndRunsTwiceSafely() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let tasks = root.appendingPathComponent("tasks")
    let journal = try await openJournal(in: root)
    do { _ = try await journal.read("../outside"); Issue.record("Unknown IDs must fail") }
    catch { #expect(error.localizedDescription.contains("exact task checkpoint ID")) }
    #expect(try await journal.importLegacy(from: tasks) == 0)

    let (running, done, verified) = (UUID().uuidString, UUID().uuidString, UUID().uuidString)
    try writeLegacyTask(id: running, status: "running", in: tasks)
    try writeLegacyTask(id: done, status: "needsReview", in: tasks)
    try writeLegacyTask(id: verified, status: "completed", verified: true, in: tasks)
    try FileManager.default.createSymbolicLink(at: tasks.appendingPathComponent(UUID().uuidString + ".json"), withDestinationURL: tasks.appendingPathComponent(done + ".json"))
    let copied = UUID().uuidString
    try FileManager.default.copyItem(at: tasks.appendingPathComponent(done + ".json"), to: tasks.appendingPathComponent(copied + ".json"))
    try "{ not json".write(to: tasks.appendingPathComponent(UUID().uuidString + ".json"), atomically: true, encoding: .utf8)
    try "x".write(to: tasks.appendingPathComponent("notes.json"), atomically: true, encoding: .utf8)

    #expect(try await journal.importLegacy(from: tasks) == 3)
    #expect(try await journal.importLegacy(from: tasks) == 0)
    let before = try await journal.list(limit: 50)
    #expect(before.count == 3)
    let old = try await journal.read(running)
    #expect(old.status == .failed && old.outcome == .interrupted && old.goal == "Old goal" && old.attempts == 3)
    #expect(try await journal.read(done).outcome == .needsReview)
    let ok = try await journal.read(verified)
    #expect(ok.status == .completed && ok.verification?.satisfied == true)
    try await journal.recoverInterrupted()
    #expect(try await journal.list(limit: 50).map(\.status) == before.map(\.status))
    #expect(FileManager.default.fileExists(atPath: tasks.appendingPathComponent(running + ".json").path))
}
