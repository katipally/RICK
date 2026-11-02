@testable import Rick
import Foundation
import RChat
import RHome
import RStore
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
}
