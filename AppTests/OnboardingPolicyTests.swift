@testable import Rick
import Foundation
import RHome
import RModels
import XCTest

final class OnboardingPolicyTests: XCTestCase {
    private func shows(_ settings: RickSettings = RickSettings(), hasKey: Bool = false, hasSessions: Bool = false) -> Bool {
        OnboardingPolicy.shouldShow(settings: settings, hasKey: hasKey, hasSessions: hasSessions)
    }

    func testFreshInstallShowsSetup() {
        XCTAssertTrue(shows())
    }

    func testFinishedSetupNeverShowsAgain() {
        var settings = RickSettings()
        settings.onboardingCompleted = true
        XCTAssertFalse(shows(settings))
    }

    func testSavedChatsMeanTheyAlreadyUseRick() {
        XCTAssertFalse(shows(hasSessions: true))
    }

    func testAProviderSkipsSetupWhateverWayItWasConfigured() {
        XCTAssertFalse(shows(hasKey: true), "a key in the Keychain")
        for route in ["auto", "pcc", "anthropic"] {
            var settings = RickSettings()
            settings.modelChain = [route]
            XCTAssertFalse(shows(settings), route)
        }
        for agreed in ["anthropic", ConsentLedger.privateCloudKey] {
            var settings = RickSettings()
            settings.cloudConsent = [agreed]
            XCTAssertFalse(shows(settings), agreed)
        }
    }

    func testAnyNonLocalLineInTheChainCountsAsAProvider() {
        var settings = RickSettings()
        settings.modelChain = ["local", "openai:gpt-5.6-sol"]
        XCTAssertFalse(shows(settings))
    }

    func testTheLocalRouteAloneIsStillAFreshInstall() {
        var settings = RickSettings()
        settings.modelChain = ["local"]
        XCTAssertTrue(shows(settings))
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
        XCTAssertFalse(SystemAccess.automation.canPrompt, "Automation is asked only when Rick first sends")
    }
}
