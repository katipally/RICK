import Foundation
import RHome
import Testing
@testable import RSync

struct KeychainMigrationTests {
    private let sources = [KeychainMigration.Source(service: "com.katipally.rick.tests.\(UUID().uuidString)", accounts: ["anthropic", "openai"])]

    @Test func withThePhoneOffNothingIsCopiedAndTheReportIsEmpty() {
        #expect(KeychainMigration.run(sources, phoneEnabled: false) == KeychainMigration.Report())
    }

    @Test func underATestRunTheMigrationStopsAtTheFirstAnswerAndCopiesNothing() {
        let report = KeychainMigration.run(sources, phoneEnabled: true)
        #expect(report.copied == 0 && report.leftLocal.isEmpty, "the in-memory Keychain has no iCloud Keychain to copy into")
    }

    @Test func aTestRunNeverTouchesTheLoginKeychain() throws {
        #expect(TestRun.isActive)
        let keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)")
        try keychain.save("secret", for: "anthropic")
        #expect(try keychain.read("anthropic") == "secret")
        #expect(try Keychain(service: keychain.service).read("anthropic") == nil, "a second handle is a fresh in-memory store, so nothing reached the system Keychain")
    }
}
