@testable import Rick
import Foundation
import RHome
import RStore
import XCTest

@MainActor
final class MeetingsWiringTests: XCTestCase {
    private func makeCore() throws -> (RickCore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-meetings-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        return (RickCore(database: try RickDatabase.inMemory(), home: home), root)
    }

    func testTurningMeetingsOnFromSettingsStartsTheServiceWithoutARelaunch() throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        var seen: [Bool] = []
        core.onMeetingsChange = { seen.append(core.settingsFile.value.meetingsEnabled) }
        try core.setMeetingsEnabled(true)
        try core.setMeetingsRetentionDays(9_999)
        try core.setMeetingsEnabled(false)
        XCTAssertEqual(seen, [true, true, false], "each in-app change reaches the service with the new settings already in place")
        XCTAssertEqual(core.settingsFile.value.meetingsRetentionDays, 365)
    }
}
