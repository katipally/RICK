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
    func testAQuitPartWayResumesSetupEvenWithAModelPicked() {
        var settings = RickSettings()
        settings.model = "anthropic:claude-sonnet-5-5"
        XCTAssertFalse(OnboardingPolicy.shouldShow(settings: settings, resuming: false), "a model picked before setup existed marks setup done")
        XCTAssertTrue(OnboardingPolicy.shouldShow(settings: settings, resuming: true))
        settings.onboardingCompleted = true
        XCTAssertFalse(OnboardingPolicy.shouldShow(settings: settings, resuming: true), "finished setup never resumes by itself")
    }

    func testTheSavedStepSurvivesARelaunchAndClearsWhenSetupEnds() throws {
        let suite = "rick-onboarding-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        XCTAssertNil(OnboardingProgress.saved(in: defaults))
        OnboardingProgress.save(.context, in: defaults)
        XCTAssertEqual(OnboardingProgress.saved(in: defaults), .context)
        OnboardingProgress.save(.system, in: defaults)
        XCTAssertEqual(OnboardingProgress.saved(in: defaults), .system)
        OnboardingProgress.save(nil, in: defaults)
        XCTAssertNil(OnboardingProgress.saved(in: defaults))
    }

    func testAStepNameThisVersionDoesNotKnowStartsOver() throws {
        let suite = "rick-onboarding-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        defaults.set("retired", forKey: OnboardingProgress.key)
        XCTAssertNil(OnboardingProgress.saved(in: defaults))
        defaults.set(2, forKey: OnboardingProgress.key)
        XCTAssertNil(OnboardingProgress.saved(in: defaults), "a raw index is not a step name, so an inserted step never shifts it")
    }
}
