@testable import Rick
import Foundation
import RHome
import XCTest

@MainActor
final class LegacyTimelineOfferTests: XCTestCase {
    private let key = "legacyTimelineOfferAnswered"

    private func rig(enabled: Bool = true) throws -> (RickHome, ProactiveCenter, UserDefaults, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-legacy-offer-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("timeline"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("timeline/shot.png"))
        let suite = "rick-legacy-offer-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var settings = ProactiveSettings()
        settings.enabled = enabled
        let center = ProactiveCenter(home: nil, settings: { settings }, environment: ProactiveEnvironment())
        return (home, center, defaults, { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) })
    }

    func testAnOfferThatCouldNotBeShownIsNotMarkedAnsweredSoItRetriesNextLaunch() async throws {
        let (home, center, defaults, cleanUp) = try rig(enabled: false)
        defer { cleanUp() }
        await LegacyTimelineOffer.present(home: home, center: center, defaults: defaults)
        XCTAssertFalse(defaults.bool(forKey: key))
    }

    func testAShownOfferIsNotAnsweredUntilThePersonPicksAnAction() async throws {
        let (home, center, defaults, cleanUp) = try rig()
        defer { cleanUp() }
        await LegacyTimelineOffer.present(home: home, center: center, defaults: defaults)
        XCTAssertFalse(defaults.bool(forKey: key))
        await center.perform("keep", on: "legacy-timeline.offer")
        XCTAssertTrue(defaults.bool(forKey: key))
    }

    func testNeverForThisAnswersTheOffer() async throws {
        let (home, center, defaults, cleanUp) = try rig()
        defer { cleanUp() }
        await LegacyTimelineOffer.present(home: home, center: center, defaults: defaults)
        center.neverForThis(id: "legacy-timeline.offer")
        await LegacyTimelineOffer.present(home: home, center: center, defaults: defaults)
        XCTAssertTrue(defaults.bool(forKey: key))
    }
}
