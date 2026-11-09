@testable import Rick
import XCTest

final class SettingsTabTests: XCTestCase {
    func testTabsAreInOrder() {
        XCTAssertEqual(SettingsTab.allCases, [.general, .brain, .voice, .privacy, .skills])
        XCTAssertEqual(SettingsTab.allCases.map(\.label), ["General", "Brain", "Voice", "Privacy", "Skills"])
    }

    func testArrowsStopAtEitherEnd() {
        XCTAssertEqual(SettingsTab.general.moved(by: -1), .general)
        XCTAssertEqual(SettingsTab.skills.moved(by: 1), .skills)
        XCTAssertEqual(SettingsTab.brain.moved(by: 1), .voice)
        XCTAssertEqual(SettingsTab.voice.moved(by: -1), .brain)
    }

    func testEveryTabHasItsOwnLabelAndSymbol() {
        let tabs = SettingsTab.allCases
        XCTAssertEqual(tabs.count, 5)
        XCTAssertEqual(Set(tabs.map(\.label)).count, tabs.count)
        XCTAssertEqual(Set(tabs.map(\.symbol)).count, tabs.count)
        XCTAssertEqual(tabs.map(\.index), Array(0..<tabs.count))
    }
}
