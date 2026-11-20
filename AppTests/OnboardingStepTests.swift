@testable import Rick
import Foundation
import RHome
import RModels
import RStore
import XCTest

@MainActor
final class OnboardingStepTests: XCTestCase {
    func testMeetingsAndVoiceComeBetweenAccessAndTryIt() {
        XCTAssertEqual(OnboardingStep.allCases, [.welcome, .brain, .access, .meetings, .voice, .tryIt])
        XCTAssertEqual(OnboardingStep.meetings.title, "Let Rick record your meetings?")
    }

    func testOnlyTheStepsThatChangeNothingByThemselvesCanBeSkipped() {
        XCTAssertEqual(OnboardingStep.allCases.filter(\.isOptional), [.brain, .access, .meetings, .voice])
    }

    func testMeetingsStartOffSoLaterAndSkipLeaveThemOff() {
        XCTAssertFalse(RickSettings().meetingsEnabled)
    }

    private func makeCore() throws -> RickCore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-onboarding-test-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        return RickCore(database: try RickDatabase.inMemory(), home: home)
    }

    func testNoModelIsSelectedUntilThePersonPicksOne() throws {
        let core = try makeCore()
        XCTAssertNil(core.selectedModel)
        XCTAssertEqual(core.modelBlocker, .noModelSelected)
        XCTAssertFalse(core.canChat)
        XCTAssertEqual(core.modelCheck, .untested)
    }

    func testPickingAModelSelectsItAndClearsItsTestAndNothingElseChangesIt() throws {
        let core = try makeCore()
        try core.setBaseURL("http://localhost:11434/v1", for: .custom)
        try core.setConsent(.custom, granted: true)
        try core.setModel(.cloud(.custom, id: "llama3"))
        XCTAssertEqual(core.selectedModel, .cloud(.custom, id: "llama3"))
        XCTAssertNil(core.modelBlocker)
        try core.setModel(.apple)
        XCTAssertEqual(core.selectedModel, .apple)
        try core.setModel(nil)
        XCTAssertNil(core.selectedModel)
    }

    func testWithdrawingConsentBlocksTheSelectedModelInsteadOfSwitching() throws {
        let core = try makeCore()
        try core.setBaseURL("http://localhost:11434/v1", for: .custom)
        try core.setConsent(.custom, granted: true)
        try core.setModel(.cloud(.custom, id: "llama3"))
        try core.setConsent(.custom, granted: false)
        XCTAssertEqual(core.selectedModel, .cloud(.custom, id: "llama3"))
        XCTAssertEqual(core.modelBlocker?.kind, .notReady)
        XCTAssertFalse(core.canChat)
    }
}
