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

    func testPickingCloudBeforeConnectingAndSkippingLeaveTheLocalRoute() throws {
        let core = try makeCore()
        XCTAssertEqual(core.modelChain, [ChainEntry(route: .local)])
        XCTAssertNil(ModelsPane.usableRoute(.yourKey, provider: .custom, connected: core.isConnected(.custom), privateCloud: core.allowsPrivateCloud))
        XCTAssertEqual(core.modelChain, [ChainEntry(route: .local)])
    }

    func testConnectingACloudProviderRoutesToItAndThisMacRoutesBack() throws {
        let core = try makeCore()
        try core.setBaseURL("http://localhost:11434/v1", for: .custom)
        try core.setConsent(.custom, granted: true)
        let route = try XCTUnwrap(ModelsPane.usableRoute(.yourKey, provider: .custom, connected: core.isConnected(.custom), privateCloud: core.allowsPrivateCloud))
        try core.setModelChain([ChainEntry(route: route)])
        XCTAssertEqual(core.modelChain, [ChainEntry(route: .cloud(.custom))])
        try core.setModelChain([ChainEntry(route: try XCTUnwrap(ModelsPane.usableRoute(.thisMac, provider: .custom, connected: true, privateCloud: false)))])
        XCTAssertEqual(core.modelChain, [ChainEntry(route: .local)])
    }
}
