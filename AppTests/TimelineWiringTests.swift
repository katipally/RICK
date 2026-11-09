@testable import Rick
import Foundation
import RChat
import RHome
import RModels
import RStore
import RTimeline
@testable import RTools
import XCTest
import os

private struct NoTimeline: TimelineSearching {
    func search(_ query: String, from: Date?, to: Date?, app: String?, limit: Int) async throws -> TimelineSearchResult { TimelineSearchResult(hits: [], keywordOnly: false) }
    func frame(id: Int64) async throws -> TimelineFrame? { nil }
}

@MainActor
final class TimelineWiringTests: XCTestCase {
    private static let tools: Set<String> = ["timeline"]

    private func makeCore() throws -> (RickCore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-timeline-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let core = RickCore(database: try RickDatabase.inMemory(), home: home, timeline: NoTimeline())
        core.screenHint = { "" }
        return (core, root)
    }

    private func names(_ core: RickCore, source: TurnSource = .notch) async -> Set<String> {
        let local = DeferredBackend(contextSize: 200_000) { LocalBackend.apple }
        let kit = await core.turnKit(source: source, local: local, localSeesImages: false, messages: [.user("hi")], turnContext: "", userWords: "hi", taskID: nil, stop: {})
        let onDevice = kit.fits.fit(window: local.contextSize).tools
        return Set(kit.tools.map(\.name)).union(onDevice.map(\.name))
    }

    private func sendToCloud(_ core: RickCore) throws {
        try core.setBaseURL("http://localhost:11434/v1", for: .custom)
        try core.setCloudModel("llama3", for: .custom)
        try core.setRoute(.cloud(.custom))
        try core.setConsent(.custom, granted: true)
    }

    func testTheTimelineToolsAreOfferedOnTheLocalRoute() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let offered = await names(core)
        XCTAssertTrue(Self.tools.isSubset(of: offered))
    }

    func testARouteThatLeavesTheMacHidesThemUnlessCloudAccessIsOn() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        try sendToCloud(core)
        let hidden = await names(core)
        XCTAssertTrue(Self.tools.isDisjoint(with: hidden), "a cloud model must not be handed the timeline")
        XCTAssertTrue(hidden.contains("files"), "the rest of the tools are still offered")
        try core.setTimelineCloudAccess(true)
        let shown = await names(core)
        XCTAssertTrue(Self.tools.isSubset(of: shown))
    }

    func testAToolCallFromOutsideChatIsNotGatedByTheCloudToggle() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        try sendToCloud(core)
        let external = await core.externalTools(taskID: nil, caller: "external").map(\.name)
        XCTAssertTrue(Self.tools.isSubset(of: Set(external)))
    }

    func testOnlyTheMacsOwnModelsStayOnTheMac() {
        XCTAssertEqual([RouteTarget.local, .apple, .pcc, .cloud(.openai)].map(\.leavesMac), [false, false, true, true])
    }

    func testTimelineSettingsApplyThroughOneChangeCallback() throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        var changes = 0
        core.onTimelineChange = { changes += 1 }
        try core.setTimelineEnabled(true)
        try core.setTimelinePaused(true)
        try core.excludeFromTimeline("com.apple.Notes")
        try core.excludeFromTimeline("com.apple.Notes")
        try core.setTimelineRetentionDays(9_999)
        XCTAssertEqual(core.settingsFile.value.timelineExcludedApps, ["com.apple.Notes"])
        XCTAssertEqual(core.settingsFile.value.timelineRetentionDays, 365)
        try core.includeInTimeline("com.apple.Notes")
        XCTAssertTrue(core.settingsFile.value.timelineExcludedApps.isEmpty)
        XCTAssertEqual(changes, 6)
    }

    private func timelineTool(_ core: RickCore, source: TurnSource = .notch) async -> TimelineTool? {
        let local = DeferredBackend(contextSize: 200_000) { LocalBackend.apple }
        let kit = await core.turnKit(source: source, local: local, localSeesImages: false, messages: [.user("hi")], turnContext: "", userWords: "hi", taskID: nil, stop: {})
        let onDevice = kit.fits.fit(window: local.contextSize).tools
        return (kit.tools + onDevice).first { $0.name == "timeline" } as? TimelineTool
    }

    func testACloudRouteWithCloudAccessOnNamesWhereTheTimelineReadGoes() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        try sendToCloud(core)
        try core.setTimelineCloudAccess(true)
        let found = await timelineTool(core)
        let tool = try XCTUnwrap(found)
        XCTAssertEqual(tool.sendsTo, RouteTarget.cloud(.custom).name)
    }

    func testTheLocalRouteAndMCPCarryNoCloudDestination() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let onMac = await timelineTool(core)
        XCTAssertNil(try XCTUnwrap(onMac).sendsTo)
        try sendToCloud(core)
        try core.setTimelineCloudAccess(true)
        let mcp = await core.externalTools(taskID: nil, caller: "external").first { $0.name == "timeline" } as? TimelineTool
        XCTAssertNil(try XCTUnwrap(mcp).sendsTo, "an external client asks through askReads, whatever the route")
    }

    func testErasingShutsTheTimelineDownForGoodAndNothingRestartsIt() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        try core.setTimelineCloudAccess(true)
        let store = TimelineStore(database: try TimelineDatabase.inMemory(), directory: core.home.timeline, embedder: nil)
        let service = TimelineService(store: store, home: core.home, settings: { RickSettings() }, away: { nil })
        core.onQuiesce { await service.shutdown() }
        let before = try await store.search("x", from: nil, to: nil, app: nil, limit: 1)
        XCTAssertTrue(before.hits.isEmpty)
        let problems = try await core.eraseAllData(includingKeys: false)
        XCTAssertTrue(problems.isEmpty)
        service.apply()
        service.start()
        await service.shutdown()
        do { _ = try await store.search("x", from: nil, to: nil, app: nil, limit: 1); XCTFail("the timeline database should be closed") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: core.home.timeline.path))
    }

    func testQuitStepsRunInOrderAndReportNothingPendingWhenTheyFinish() async {
        let order = OSAllocatedUnfairLock(initialState: [String]())
        let pending = await AppDelegate.runQuitSteps(within: .seconds(2), [
            ("a", { order.withLock { $0.append("a") } }),
            ("b", { order.withLock { $0.append("b") } })
        ])
        XCTAssertNil(pending)
        XCTAssertEqual(order.withLock { $0 }, ["a", "b"])
    }

    func testQuitGivesUpOnAStuckStepNamesItAndNeverStartsTheRest() async throws {
        let ranAfter = OSAllocatedUnfairLock(initialState: false)
        let started = ContinuousClock.now
        let pending = await AppDelegate.runQuitSteps(within: .milliseconds(100), [
            ("stuck", { await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in } }),
            ("after", { ranAfter.withLock { $0 = true } })
        ])
        XCTAssertEqual(pending, "stuck")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(ranAfter.withLock { $0 })
    }

    func testQuitCancelsTheFirstRequestWaitsDuringShutdownAndProceedsAfterIt() {
        var gate = QuitGate()
        XCTAssertEqual(gate.request(), .shutDown)
        XCTAssertEqual(gate.request(), .wait)
        gate.shutdownEnded()
        XCTAssertEqual(gate.request(), .proceed)
        XCTAssertEqual(gate.request(), .proceed)
    }
}
