@testable import Rick
import Foundation
import RChat
import RHome
import RStore
import RTimeline
import XCTest

@MainActor
final class ScreenMemoryTests: XCTestCase {
    private func makeCore() throws -> (RickCore, RickHome) {
        let home = RickHome(root: FileManager.default.temporaryDirectory.appendingPathComponent("rick-screen-memory-\(UUID().uuidString)"))
        try home.prepare()
        return (RickCore(database: try RickDatabase.inMemory(), home: home), home)
    }

    func testTheInboxLivesUnderTheProactiveFolderAndSavesToTheCoresMemory() async throws {
        let (core, home) = try makeCore()
        core.screenMemory.add([ScreenMemoryCandidate(id: "a", text: "Sam Lee is the design lead at Acme", quote: "Sam Lee, Design Lead", bundleID: "com.example.notes", appName: "Notes", time: .now, frameID: nil)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.proactive.appendingPathComponent("screen-memory.json").path))
        let saved = await core.screenMemory.save(core.screenMemory.pending[0])
        XCTAssertTrue(saved)
        let facts = await core.toolSystem.memory?.facts().map(\.text)
        XCTAssertEqual(facts, ["Sam Lee is the design lead at Acme"])
    }

    func testAChipTheUserDeclinedStaysDeclinedAfterARelaunch() throws {
        let (core, home) = try makeCore()
        let fact = try XCTUnwrap(MemorySuggestions.vet(["The user cat is called Pixel"], from: "My cat is called Pixel.", known: []).first)
        MemorySuggester(core: core).decline(fact)
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.proactive.appendingPathComponent("declined-facts.json").path))
        XCTAssertEqual(MemorySuggester(core: core).declined, ["the user cat is called pixel"])
    }
}
