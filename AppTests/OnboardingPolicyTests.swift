@testable import Rick
import Foundation
import RHome
import RModels
import XCTest

final class OnboardingPolicyTests: XCTestCase {
    private func shows(_ settings: RickSettings = RickSettings()) -> Bool {
        OnboardingPolicy.shouldShow(settings: settings)
    }

    func testFreshInstallShowsSetup() {
        XCTAssertTrue(shows())
    }

    func testFinishedSetupNeverShowsAgain() {
        var settings = RickSettings()
        settings.onboardingCompleted = true
        XCTAssertFalse(shows(settings))
    }

    func testAnySelectedModelSkipsSetupAndAKeyOrConsentAloneDoesNot() {
        for model in ["apple", "pcc", "anthropic:claude-sonnet-5-5"] {
            var settings = RickSettings()
            settings.model = model
            XCTAssertFalse(shows(settings), model)
        }
        var consented = RickSettings()
        consented.cloudConsent = ["anthropic", ConsentLedger.privateCloudKey]
        XCTAssertTrue(shows(consented), "agreeing to a provider is not choosing a model")
    }

    func testClosingSetupWithNoModelDoesNotBringItBackAndLeavesTheModelNil() {
        var settings = RickSettings()
        settings.onboardingCompleted = true
        XCTAssertFalse(shows(settings))
        XCTAssertNil(settings.model)
    }

    func testCompletionSurvivesTheSettingsFile() throws {
        XCTAssertFalse(try RickSettings.decode(Data(#"{"voice_key": "fn"}"#.utf8)).onboardingCompleted, "an older file has no flag")
        var settings = RickSettings()
        settings.onboardingCompleted = true
        let data = try settings.encoded()
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"onboarding_completed\" : true"))
        XCTAssertTrue(try RickSettings.decode(data).onboardingCompleted)
    }

    func testEveryPermissionRowHasItsOwnTitleAndPane() {
        let rows = SystemAccess.allCases
        XCTAssertEqual(Set(rows.map(\.title)).count, rows.count)
        XCTAssertEqual(Set(rows.map(\.settings)).count, rows.count)
        XCTAssertTrue(rows.allSatisfy { $0.settings.scheme == "x-apple.systempreferences" })
        XCTAssertTrue(SystemAccess.computerUse.promptShowsOnce, "Computer use is Accessibility and Screen Recording, whose prompts show once")
    }
}
