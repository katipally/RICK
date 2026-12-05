import Foundation
import os
import Testing
@testable import RChat
import RHome

/// The learner's fallback chain with stand-in models: one repair retry, then Apple's on-device model, then paused. The mark never moves on a failure.
struct MemoryLearnerTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let said = "My sister Mia lives in Lisbon now"
    private let good = #"ADD | fact | 1 | "My sister Mia lives in Lisbon" | The user's sister Mia lives in Lisbon."#

    private final class Calls: Sendable {
        let count = OSAllocatedUnfairLock(initialState: [String: Int]())
        func note(_ name: String) { count.withLock { $0[name, default: 0] += 1 } }
        subscript(name: String) -> Int { count.withLock { $0[name] ?? 0 } }
    }

    private func model(_ name: String, remote: Bool = true, calls: Calls, reply: @escaping @Sendable () throws -> String) -> LearnerModel {
        LearnerModel(name: name, window: 32_000, remote: remote) { _, _ in
            calls.note(name)
            return try reply()
        }
    }

    private func learner(_ store: MemoryStore, ask: @escaping @Sendable () async throws(SideJobRefusal) -> LearnerModel, onDevice: LearnerModel?) -> MemoryLearner {
        let message = LearnerMessage(id: "m1", text: said, at: start)
        return MemoryLearner(store: store, lessons: nil, messages: { mark in mark.map { $0.createdAt >= message.at } == true ? [] : [message] }, ask: ask,
                             askOnDevice: onDevice.map { device in { @Sendable () async -> LearnerModel? in device } }, policy: { LearnerPolicy(saves: true, offers: true) }, report: { _ in }, now: { [start] in start })
    }

    private func store() -> (MemoryStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rick-learner-\(UUID().uuidString)", isDirectory: true)
        return (MemoryStore(directory: directory, embedder: nil), directory)
    }

    @Test func anUnreadableAnswerIsAskedOnceMoreThenTheOnDeviceModelLearnsAndTheMarkMoves() async throws {
        let (memory, directory) = store()
        defer { try? FileManager.default.removeItem(at: directory) }
        let calls = Calls()
        let cloud = model("cloud", calls: calls) { "I think the user has a sister." }
        let device = model("device", remote: false, calls: calls) { [good] in good }
        let reader = learner(memory, ask: { cloud }, onDevice: device)
        #expect(await reader.runIfDue(now: start) == .done)
        #expect(calls["cloud"] == 2 && calls["device"] == 1)
        #expect(await memory.reflectMark()?.messageID == "m1")
        #expect(await memory.facts().map(\.status) == [.learned])
        #expect(await reader.state == .idle(lastRun: start, model: "device"))
    }

    @Test func whenEveryModelFailsToAnswerReadablyTheLearnerPausesAndTheMarkStays() async throws {
        let (memory, directory) = store()
        defer { try? FileManager.default.removeItem(at: directory) }
        let calls = Calls()
        let cloud = model("cloud", calls: calls) { "nope" }
        let device = model("device", remote: false, calls: calls) { "still nope" }
        let reader = learner(memory, ask: { cloud }, onDevice: device)
        #expect(await reader.runIfDue(now: start) == .paused)
        #expect(await memory.reflectMark() == nil)
        guard case .paused = await reader.state else { Issue.record("not paused"); return }
        #expect(await reader.runIfDue(now: start.addingTimeInterval(60)) == .skipped, "a paused learner waits for Retry or its own retry time")
        #expect(calls["cloud"] == 2)
        #expect(await reader.runIfDue(now: start.addingTimeInterval(MemoryLearner.pausedRetry + 1)) == .paused)
        #expect(calls["cloud"] == 4)
        await reader.retry()
        #expect(calls["cloud"] == 6 && calls["device"] == 3)
        #expect(await memory.reflectMark() == nil)
    }

    @Test func aProviderFailureFallsBackToTheDeviceAndOtherwiseFailsWithoutMovingTheMark() async throws {
        let (memory, directory) = store()
        defer { try? FileManager.default.removeItem(at: directory) }
        let calls = Calls()
        let cloud = model("cloud", calls: calls) { throw HTTPFailure(status: 500) }
        #expect(await learner(memory, ask: { cloud }, onDevice: nil).runIfDue(now: start) == .failed(HTTPFailure(status: 500).localizedDescription))
        #expect(calls["cloud"] == 1, "a provider failure is not a bad answer, so no repair retry")
        #expect(await memory.reflectMark() == nil)
        let device = model("device", remote: false, calls: calls) { [good] in good }
        #expect(await learner(memory, ask: { cloud }, onDevice: device).runIfDue(now: start) == .done)
        #expect(await memory.reflectMark()?.messageID == "m1")
    }

    @Test func aRefusalForWantOfAModelSkipsTheDeviceButASpentBudgetUsesIt() async throws {
        let (memory, directory) = store()
        defer { try? FileManager.default.removeItem(at: directory) }
        let calls = Calls()
        let device = model("device", remote: false, calls: calls) { [good] in good }
        let none = learner(memory, ask: { () async throws(SideJobRefusal) -> LearnerModel in throw .noModel }, onDevice: device)
        #expect(await none.runIfDue(now: start) == .refused(.noModel) && calls["device"] == 0)
        let broke = learner(memory, ask: { () async throws(SideJobRefusal) -> LearnerModel in throw .budgetSpent }, onDevice: device)
        #expect(await broke.runIfDue(now: start) == .done && calls["device"] == 1)
    }
}
