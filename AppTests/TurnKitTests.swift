@testable import Rick
import Foundation
import FoundationModels
import RChat
import RHome
import RStore
import RTools
import XCTest

@MainActor
final class TurnKitTests: XCTestCase {
    private func makeCore() throws -> (RickCore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-kit-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        return (RickCore(database: try RickDatabase.inMemory(), home: home), root)
    }

    private func kit(_ core: RickCore, window: Int) async -> TurnKit {
        let local = DeferredBackend(contextSize: window) { LocalBackend.apple }
        return await core.turnKit(local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("hi")], turnContext: "", userWords: "hi",
                                  taskID: nil, caller: "test", stop: {})
    }

    func testASmallWindowDefersToolsToFindToolsAndALargeOneSendsThemAll() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let small = await kit(core, window: 2_048), large = await kit(core, window: 200_000)
        let smallNames = Set(small.tools.map(\.name)), largeNames = Set(large.tools.map(\.name))
        XCTAssertTrue(smallNames.contains("find_tools") && smallNames.contains("use_tool"))
        XCTAssertTrue(small.request.system.contains("More tools, not listed here"))
        XCTAssertTrue(largeNames.contains("find_tools") && !largeNames.contains("use_tool"))
        XCTAssertFalse(large.request.system.contains("More tools, not listed here"))
        XCTAssertLessThan(smallNames.count, largeNames.count)
    }

    func testTheCommandLineAndTheNotchGetTheSameToolsForTheSameWindow() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = DeferredBackend(contextSize: 16_384) { LocalBackend.apple }
        func names(_ caller: String) async -> [String] {
            await core.turnKit(local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("hi")], turnContext: "", userWords: "hi", taskID: nil, caller: caller, stop: {}).tools.map(\.name).sorted()
        }
        let cli = await names("cli"), chat = await names("chat")
        XCTAssertEqual(cli, chat)
        XCTAssertTrue(cli.contains("find_tools"))
    }

    func testAFallbackWindowGetsItsOwnToolsPromptAndResultBudget() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = DeferredBackend(contextSize: 2_048) { LocalBackend.apple }
        let kit = await core.turnKit(local: local, localSeesImages: false, model: ModelArgument("local"), windows: [200_000, 2_048], messages: [.user("hi")], turnContext: "", userWords: "hi",
                                     taskID: nil, caller: "test", stop: {})
        let cloud = kit.fits.fit(window: 200_000), small = kit.fits.fit(window: 2_048)
        XCTAssertEqual(kit.tools.map(\.name), cloud.tools.map(\.name))
        XCTAssertEqual(kit.request.system, cloud.system)
        XCTAssertFalse(cloud.tools.map(\.name).contains("use_tool"))
        XCTAssertTrue(small.tools.map(\.name).contains("use_tool") && small.system.contains("More tools, not listed here"))
        XCTAssertLessThan(small.tools.count, cloud.tools.count)
        XCTAssertTrue(cloud.tools.map(\.name).contains("render_ui") && cloud.tools.map(\.name).contains("update_ui"))
        XCTAssertFalse(small.tools.map(\.name).contains("render_ui"))
        XCTAssertTrue(small.system.contains("render_ui"), "a deferred card tool is still named so find_tools can be asked for it")
        XCTAssertEqual(kit.fits.adapt(window: 2_048, request: kit.request).system, small.system)
        XCTAssertEqual(kit.fits.fit(window: 8_192).system, small.system, "a window between two built ones takes the smaller")
        func listing(_ fit: TurnFit) async throws -> Int {
            let tool = try XCTUnwrap(fit.tools.first { $0.name == "find_tools" } as? FindToolsTool)
            return try await tool.call(arguments: FindToolsArguments(GeneratedContent(json: #"{"query":"","offset":0}"#))).count
        }
        let large = try await listing(cloud), tight = try await listing(small)
        XCTAssertGreaterThan(large, tight)
        XCTAssertLessThan(tight, 1_500)
    }

    func testWaitUntilIsSizedLikeAnyToolAndOnlyOfferedToATaskThatCanWait() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        func kit(window: Int, taskID: TaskID?) async -> TurnKit {
            let local = DeferredBackend(contextSize: window) { LocalBackend.apple }
            return await core.turnKit(local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("hi")], turnContext: "", userWords: "hi", taskID: taskID, caller: "chat", waits: core.waitStore, stop: {})
        }
        let large = await kit(window: 200_000, taskID: "t_wait"), small = await kit(window: 2_048, taskID: "t_wait"), none = await kit(window: 200_000, taskID: nil)
        XCTAssertTrue(large.tools.map(\.name).contains("wait_until"))
        XCTAssertFalse(small.tools.map(\.name).contains("wait_until"), "a small window defers it")
        XCTAssertTrue(small.request.system.contains("wait_until"), "and still names it for find_tools")
        XCTAssertFalse(none.tools.map(\.name).contains("wait_until"), "a turn with no task has nothing to park")
    }
}
