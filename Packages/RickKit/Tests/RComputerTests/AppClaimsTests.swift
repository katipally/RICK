import Foundation
import Testing
@testable import RChat
@testable import RComputer

private final class Owner {}

@MainActor private func consent() -> AppConsent { AppConsent(approveApp: { _ in true }, approveAction: { _ in true }) }

@MainActor
struct AppClaimsTests {
    @Test func aSecondOwnerIsRefusedUntilTheFirstReleases() throws {
        let claims = AppClaims()
        let first = Owner(), second = Owner()
        try claims.claim("com.apple.Notes", app: "Notes", by: first)
        try claims.claim("com.apple.Notes", app: "Notes", by: first)
        try claims.claim("com.apple.Mail", app: "Mail", by: second)
        #expect(throws: SoftFailure.self) { try claims.claim("com.apple.Notes", app: "Notes", by: second) }
        claims.release(by: first)
        try claims.claim("com.apple.Notes", app: "Notes", by: second)
        #expect(throws: SoftFailure.self) { try claims.claim("com.apple.Mail", app: "Mail", by: first) }
    }

    @Test func theRefusalNamesTheAppAndWhatToDo() {
        let claims = AppClaims()
        let first = Owner(), second = Owner()
        try? claims.claim("com.apple.Notes", app: "Notes", by: first)
        do { try claims.claim("com.apple.Notes", app: "Notes", by: second) } catch { #expect(error.localizedDescription == "Notes is being used by another task. Choose another app or wait.") }
    }

    @Test func anOwnerThatIsGoneHoldsNothing() throws {
        let claims = AppClaims()
        var gone: Owner? = Owner()
        try claims.claim("com.apple.Notes", app: "Notes", by: gone!)
        gone = nil
        try claims.claim("com.apple.Notes", app: "Notes", by: Owner())
    }

    @Test func twoTasksCannotUseOneAppAndFinishingFreesIt() async throws {
        let (first, second, claims) = (consent(), consent(), AppClaims())
        first.claims = claims; second.claims = claims
        try await first.authorizeApp(bundleID: "test.claims.app", appName: "Claimed", action: "click")
        await #expect(throws: SoftFailure.self) { try await second.authorizeApp(bundleID: "test.claims.app", appName: "Claimed", action: "click") }
        await #expect(throws: SoftFailure.self) { try await second.authorize(bundleID: "test.claims.app", appName: "Claimed", action: "type") }
        first.releaseClaims()
        try await second.authorizeApp(bundleID: "test.claims.app", appName: "Claimed", action: "click")
        second.releaseClaims()
    }
}
