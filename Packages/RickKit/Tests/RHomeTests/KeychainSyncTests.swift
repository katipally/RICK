import Foundation
import Security
import Testing
import RHome

private func fresh() -> String { "com.katipally.rick.tests.\(UUID().uuidString)" }

@Test func aSynchronizableKeychainUnderTestsStaysInMemory() throws {
    let keychain = Keychain(service: fresh(), accessGroup: "TEAM.com.katipally.rick.shared", synchronizable: true)
    #expect(try keychain.read("anthropic") == nil)
    try keychain.save("first", for: "anthropic")
    try keychain.save("second", for: "anthropic")
    #expect(try keychain.read("anthropic") == "second")
    try keychain.delete("anthropic")
    #expect(try keychain.read("anthropic") == nil)
    try keychain.delete("anthropic")
}

@Test func theSharedKeychainIsItsOwnStoreAndHasNoGroupInATestRun() throws {
    let service = fresh()
    #expect(Keychain.sharedGroup == nil)
    let shared = Keychain.shared(service: service)
    try shared.save("key", for: "openai")
    #expect(try shared.read("openai") == "key")
    #expect(try Keychain.shared(service: service).read("openai") == nil, "each one is its own store")
    #expect(try Keychain(service: service).read("openai") == nil, "a plain Keychain never sees a synchronizable one")
}

@Test func theExistingInitializerStillBuildsAPlainKeychain() throws {
    let keychain = Keychain(service: fresh(), inMemory: true)
    try keychain.save("value", for: "account", accessible: kSecAttrAccessibleAfterFirstUnlock)
    #expect(try keychain.read("account") == "value")
    #expect(keychain.service.hasPrefix("com.katipally.rick.tests."))
}
