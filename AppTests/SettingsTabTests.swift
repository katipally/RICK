@testable import Rick
import XCTest

final class SettingsTabTests: XCTestCase {
    func testTabsAreInOrder() {
        XCTAssertEqual(SettingsTab.allCases, [.general, .models, .voice, .privacy, .extensions])
        XCTAssertEqual(SettingsTab.allCases.map(\.label), ["General", "Models", "Voice", "Privacy", "Extensions"])
    }

    func testArrowsStopAtEitherEnd() {
        XCTAssertEqual(SettingsTab.general.moved(by: -1), .general)
        XCTAssertEqual(SettingsTab.extensions.moved(by: 1), .extensions)
        XCTAssertEqual(SettingsTab.models.moved(by: 1), .voice)
        XCTAssertEqual(SettingsTab.voice.moved(by: -1), .models)
    }

    func testEveryTabHasItsOwnLabelAndSymbol() {
        let tabs = SettingsTab.allCases
        XCTAssertEqual(tabs.count, 5)
        XCTAssertEqual(Set(tabs.map(\.label)).count, tabs.count)
        XCTAssertEqual(Set(tabs.map(\.symbol)).count, tabs.count)
        XCTAssertEqual(tabs.map(\.index), Array(0..<tabs.count))
    }
}
