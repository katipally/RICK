import Foundation
import Testing
@testable import RSources

private let redactor = Redactor()

@Test func cardNumbersNeedALuhnCheck() {
    #expect(redactor.redact("pay 4111 1111 1111 1111 now") == "pay [redacted] now")
    #expect(redactor.redact("pay 4111-1111-1111-1111.") == "pay [redacted].")
    #expect(redactor.redact("order 4111 1111 1111 1112 shipped") == "order 4111 1111 1111 1112 shipped")
    #expect(redactor.redact("call 555 0100 any time") == "call 555 0100 any time")
}

@Test func aCardAfterOtherNumbersIsStillBlanked() {
    for text in ["Item 7 4111 1111 1111 1111", "Item 7 4111-1111-1111-1111 paid", "2024-05-12 10 30 4111 1111 1111 1111"] {
        let result = redactor.redact(text)
        #expect(result.contains("[redacted]") && !result.contains("4111"), "\(result)")
    }
    #expect(redactor.redact("Item 7 4111 1111 1111 1111 and 5500 0000 0000 0004 end") .filter(\.isNumber).count <= 1)
    #expect(redactor.redact("Item 7 4111 1111 1111 1112") == "Item 7 4111 1111 1111 1112")
}

@Test func pageAddressesKeepOnlySchemeHostAndPath() {
    #expect(redactor.redact(url: "https://user:pw@example.com:8443/a/b?token=x&code=1#frag") == "https://example.com:8443/a/b")
    #expect(redactor.redact(url: "http://example.com") == "http://example.com")
    #expect(redactor.redact(url: "https://example.com/pay/4111111111111111") == "https://example.com/pay/[redacted]")
    #expect(redactor.redact(url: "http://[bad") == nil)
}

@Test func socialSecurityNumbersAreBlankedOnlyWhenTheyCouldBeReal() {
    #expect(redactor.redact("ssn 123-45-6789 ok") == "ssn [redacted] ok")
    #expect(redactor.redact("000-12-3456 and 123-00-4567 and 987-65-4321") == "000-12-3456 and 123-00-4567 and 987-65-4321")
}

@Test func keysTokensAndPrivateKeysAreBlanked() {
    let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N"
    #expect(redactor.redact("token \(jwt) end") == "token [redacted] end")
    #expect(redactor.redact("key ghp_abcdefghijklmnopqrstuvwxyz0123 here") == "key [redacted] here")
    #expect(redactor.redact("AWS AKIAABCDEFGHIJKLMNOP") == "AWS [redacted]")
    #expect(redactor.redact("Authorization: Bearer abcdefghijklmnop1234567890") == "Authorization: [redacted]")
    #expect(redactor.redact("git clone https://user:hunter2@example.com/repo") == "git clone https://[redacted]@example.com/repo")
    let block = "a\n-----BEGIN RSA PRIVATE KEY-----\nMIIEow\nabc\n-----END RSA PRIVATE KEY-----\nb"
    #expect(redactor.redact(block) == "a\n[redacted]\nb")
    #expect(redactor.redact("-----BEGIN PRIVATE KEY-----\ncut off") == "[redacted]")
}

@Test func ordinaryTextIsUntouchedAndEmptyIsSafe() {
    let text = "Meeting at 10:30 on 2026-11-05, room 4021. Total $1,234.56"
    #expect(redactor.redact(text) == text)
    #expect(redactor.redact("") == "")
}
