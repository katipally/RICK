@testable import Rick
import RHome
import XCTest

final class SettingsIndexTests: XCTestCase {
    func testEverySchemaKeyHasOneHomeAndNoHomeIsStale() {
        let keys = SettingsSchema.all.map(\.key)
        XCTAssertEqual(keys.filter { SettingsIndex.home(of: $0) == nil }, [], "a setting with no place in the app")
        XCTAssertEqual(Set(SettingsIndex.homes.keys).subtracting(keys), [], "a home for a key the schema no longer has")
    }

    func testMemoryLearningLivesBesideMemory() {
        XCTAssertEqual(SettingsIndex.home(of: "learn_automatically"), .routines(.memory, section: "Learning"))
        XCTAssertEqual(SettingsIndex.home(of: "proactive.quiet_hours"), .settings(.general, section: "Proactive"))
    }
}
