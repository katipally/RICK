@testable import Rick
import Foundation
import RHome
import RModels
import RStore
import XCTest

@MainActor
final class OnboardingStepTests: XCTestCase {
    func testRememberComesBetweenAccessAndTryIt() {
        XCTAssertEqual(OnboardingStep.allCases, [.welcome, .brain, .access, .remember, .tryIt])
        XCTAssertEqual(OnboardingStep.remember.title, "Let Rick remember your screen?")
    }

    func testOnlyTheStepsThatChangeNothingByThemselvesCanBeSkipped() {
        XCTAssertEqual(OnboardingStep.allCases.filter(\.isOptional), [.brain, .access, .remember])
    }

    func testTimeTravelStartsOffSoLaterAndSkipLeaveItOff() {
        let settings = RickSettings()
        XCTAssertFalse(settings.timelineEnabled)
        XCTAssertFalse(settings.timelinePaused)
        XCTAssertFalse(settings.timelineCloudAccess)
    }

    private func makeCore() throws -> RickCore {
        let home = RickHome(root: FileManager.default.temporaryDirectory.appendingPathComponent("rick-onboarding-test-\(UUID().uuidString)"))
        try home.prepare()
        return RickCore(database: try RickDatabase.inMemory(), home: home)
    }

    func testPickingCloudBeforeConnectingAndSkippingLeaveTheLocalRoute() throws {
        let core = try makeCore()
        XCTAssertEqual(core.routePreference, .local)
        XCTAssertNil(ModelsPane.usableRoute(.yourKey, provider: .custom, connected: core.isConnected(.custom), privateCloud: core.allowsPrivateCloud))
        XCTAssertEqual(core.routePreference, .local)
    }

    func testConnectingACloudProviderRoutesToItAndThisMacRoutesBack() throws {
        let core = try makeCore()
        try core.setBaseURL("http://localhost:11434/v1", for: .custom)
        try core.setConsent(.custom, granted: true)
        let route = try XCTUnwrap(ModelsPane.usableRoute(.yourKey, provider: .custom, connected: core.isConnected(.custom), privateCloud: core.allowsPrivateCloud))
        try core.setRoute(route)
        XCTAssertEqual(core.routePreference, .cloud(.custom))
        try core.setRoute(try XCTUnwrap(ModelsPane.usableRoute(.thisMac, provider: .custom, connected: true, privateCloud: false)))
        XCTAssertEqual(core.routePreference, .local)
    }
}
