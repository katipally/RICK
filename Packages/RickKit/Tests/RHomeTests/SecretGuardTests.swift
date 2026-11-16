import Testing
@testable import RHome

@Test func ordinaryTitlesWithCredentialWordsAndShortNumbersAreNotSecrets() {
    for title in ["Suitcase pins 767", "Pin the poster 12", "Passport renewal 2027", "Key lime pie x3", "Pass the salt 2", "Code review at 3pm 4",
                  "7F1B6C52-9D3E-4A1B-8C77-5E2A1D0F3B49 | 2026-11-17 09:00 | Suitcase pins 767 | [Reminders]",
                  "E4A1C2B3-1111-4222-8333-944455566677@1794812400 | Standup"] {
        #expect(!SecretGuard.looksSecret(title), "\(title)")
    }
}

@Test func labelledAndShapedCredentialsStayRecognised() {
    for secret in ["PIN: 1234", "pin = 4821", "password: hunter2", "my passcode is 9921", "token: 7F1B6C52-9D3E-4A1B-8C77-5E2A1D0F3B49",
                   "sk-ant-api03-abcdefghijklmnopqrstu", "ghp_abcdefghijklmnopqrstuvwxyz0123", "xoxb-1234567890-abcdef", "AKIAABCDEFGHIJKLMNOP",
                   "-----BEGIN RSA PRIVATE KEY-----", "card 4111 1111 1111 1111", "9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c0000",
                   "7F1B6C52-9D3E-4A1B-8C77-5E2A1D0F3B49-extra1234"] {
        #expect(SecretGuard.looksSecret(secret), "\(secret)")
    }
}

private let someID = "7F1B6C52-9D3E-4A1B-8C77-5E2A1D0F3B49"

@Test func reminderAndEventIdsStayVisibleInToolOutput() {
    for line in [someID, "\(someID)@1794812400", "id: \(someID)", "Created reminder \(someID) for tomorrow", "event \(someID)@1794812400 | Standup | Keynote rehearsal"] {
        #expect(!SecretGuard.looksSecret(line), "\(line)")
    }
}

@Test func uuidNextToACredentialLabelIsRedacted() {
    for line in ["token: \(someID)", "TOKEN=\(someID)", "\"api_key\": \"\(someID)\"", "'secret' : '\(someID)'", "Authorization: Bearer \(someID)",
                 "Authorization: \(someID)", "X-Api-Key: \(someID)", "session_id = \(someID)", "password: \(someID)", "credential=\(someID)@1794812400"] {
        #expect(SecretGuard.looksSecret(line), "\(line)")
    }
}

@Test func veryLongLinesAreScannedWithoutBlowingUp() {
    let filler = String(repeating: "key ", count: 50_000)
    let clock = ContinuousClock()
    var verdicts: (Bool, Bool) = (true, false)
    let took = clock.measure { verdicts = (SecretGuard.looksSecret(filler + someID), SecretGuard.looksSecret(filler + "token: \(someID)")) }
    #expect(verdicts == (false, true))
    #expect(took < .seconds(5))
}

@Test func nonASCIITextIsNeitherMissedNorFlagged() {
    #expect(!SecretGuard.looksSecret("Prüfen: Müllabfuhr 週末 🧾 \(someID)"))
    #expect(SecretGuard.looksSecret("トークン token: \(someID) 🔑"))
    #expect(SecretGuard.looksSecret("パスワード password: hunter2 café"))
}
