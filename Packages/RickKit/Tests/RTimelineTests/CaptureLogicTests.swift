import Foundation
import Testing
@testable import RTimeline

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

// MARK: Trigger debounce

@Test func aBurstOfEventsBecomesOneCaptureAfterTheDebounce() {
    var debouncer = TriggerDebouncer()
    debouncer.note(.click, at: t0)
    debouncer.note(.click, at: t0 + 0.05)
    #expect(debouncer.take(at: t0 + 0.19, lastCapture: nil) == nil)
    #expect(debouncer.take(at: t0 + 0.21, lastCapture: nil) == .click)
    #expect(debouncer.take(at: t0 + 5, lastCapture: nil) == nil)
}

@Test func theSoftFloorDropsSoftTriggersButNeverHardOnes() {
    var debouncer = TriggerDebouncer()
    debouncer.note(.click, at: t0)
    #expect(debouncer.take(at: t0 + 0.3, lastCapture: t0 - 1.0) == nil)
    debouncer.note(.app, at: t0 + 1)
    #expect(debouncer.take(at: t0 + 1.3, lastCapture: t0 + 1.2) == .app)
    debouncer.note(.probe, at: t0 + 2)
    #expect(debouncer.take(at: t0 + 2.3, lastCapture: t0 + 0.7) == .probe)
}

@Test func aHardTriggerReplacesAHeldSoftOneAndTheEarliestDeadlineWins() {
    var debouncer = TriggerDebouncer()
    debouncer.note(.typing, at: t0)
    #expect(abs(debouncer.due!.timeIntervalSince(t0 + 0.7)) < 0.001)
    debouncer.note(.window, at: t0 + 0.1)
    #expect(abs(debouncer.due!.timeIntervalSince(t0 + 0.3)) < 0.001)
    #expect(debouncer.pending?.trigger == .window)
    debouncer.note(.click, at: t0 + 0.2)
    #expect(debouncer.pending?.trigger == .window)
}

@Test func typingAndScrollingWaitForQuiet() {
    var debouncer = TriggerDebouncer()
    for step in 0..<5 { debouncer.note(.typing, at: t0 + Double(step) * 0.3) }
    #expect(debouncer.take(at: t0 + 1.8, lastCapture: nil) == nil)
    #expect(debouncer.take(at: t0 + 1.95, lastCapture: nil) == .typing)
    debouncer.note(.scroll, at: t0 + 3)
    debouncer.note(.scroll, at: t0 + 3.3)
    #expect(abs(debouncer.due!.timeIntervalSince(t0 + 3.7)) < 0.001)
}

// MARK: Privacy gate

private func gate(excluded: [String] = [], sensitive: [String] = []) -> PrivacyGate { PrivacyGate(excluded: excluded, sensitive: sensitive, ownBundleID: "com.test.rick") }

@Test func excludedSensitiveAndOwnAppsAreSkippedByTheirIdentity() {
    let gate = gate(excluded: ["com.example.Secrets"], sensitive: ["com.example.vault"])
    #expect(gate.checkApp(bundleID: "com.example.secrets", name: "Secrets") == .skip("excluded"))
    #expect(gate.checkApp(bundleID: "com.example.vault", name: "Vault") == .skip("excluded"))
    #expect(gate.checkApp(bundleID: "com.agilebits.onepassword7", name: "1Password") == .skip("excluded"))
    #expect(gate.checkApp(bundleID: "com.test.rick", name: "Rick") == .skip("excluded"))
    #expect(gate.checkApp(bundleID: "com.apple.notes", name: "Notes") == .allow)
    #expect(gate.hiddenApps.contains("com.example.secrets") && gate.hiddenApps.contains("com.example.vault"))
}

@Test func privateBrowserTitlesAreSkippedInManyLanguages() {
    let gate = gate()
    for title in ["Example - Google Chrome (Incognito)", "Apple — Private Browsing", "Bing - InPrivate", "Page — Private", "Navigation privée - Firefox",
                  "Navegación privada", "Privates Fenster", "Navegação anônima", "无痕浏览 - Chrome", "シークレット ウィンドウ", "Приватное окно"] {
        #expect(gate.checkWindow(bundleID: "com.google.Chrome", title: title, sensitivePane: false) == .skip("excluded"), "\(title)")
    }
    #expect(gate.checkWindow(bundleID: "com.google.Chrome", title: "Apple", sensitivePane: false) == .allow)
}

@Test func theBareWordPrivateOnlyCountsInsideABrowser() {
    let gate = gate()
    #expect(gate.checkWindow(bundleID: "com.apple.notes", title: "Private ideas", sensitivePane: false) == .allow)
    #expect(gate.checkWindow(bundleID: "com.apple.notes", title: "Incognito plan", sensitivePane: false) == .skip("excluded"))
    #expect(gate.checkWindow(bundleID: "com.apple.Safari", title: "Private ideas", sensitivePane: false) == .skip("excluded"))
}

@Test func anUnreadableTitleFailsClosedInABrowserOnly() {
    let gate = gate()
    #expect(gate.checkWindow(bundleID: "com.apple.Safari", title: nil, sensitivePane: false) == .skip("excluded"))
    #expect(gate.checkWindow(bundleID: "com.apple.notes", title: nil, sensitivePane: false) == .allow)
    #expect(gate.checkWindow(bundleID: "com.apple.systempreferences", title: "Privacy", sensitivePane: true) == .skip("excluded"))
}

@Test func privateAndUnreadableBrowserWindowsAreCutOutEvenWhenNotFocused() {
    let gate = gate(excluded: ["com.example.Secrets"])
    #expect(gate.hidesWindow(bundleID: "com.google.Chrome", title: "Bank - Google Chrome (Incognito)"))
    #expect(gate.hidesWindow(bundleID: "com.apple.Safari", title: "Private ideas"))
    #expect(gate.hidesWindow(bundleID: "com.apple.Safari", title: nil))
    #expect(gate.hidesWindow(bundleID: "com.apple.notes", title: "Incognito plan"))
    #expect(!gate.hidesWindow(bundleID: "com.google.Chrome", title: "Apple"))
    #expect(!gate.hidesWindow(bundleID: "com.apple.notes", title: "Private ideas"))
    #expect(!gate.hidesWindow(bundleID: "", title: nil))
}

@Test func browserForksBetasAndNightliesFailClosedLikeTheirParents() {
    let gate = gate()
    for id in ["com.google.Chrome.beta", "com.google.Chrome.dev", "com.microsoft.edgemac.Beta", "org.mozilla.nightly", "org.mozilla.firefox", "company.thebrowser.Browser",
               "company.thebrowser.dia", "com.brave.Browser.nightly", "com.operasoftware.OperaGX", "com.vivaldi.Vivaldi", "app.zen-browser.zen", "com.apple.SafariTechnologyPreview"] {
        #expect(PrivacyGate.isBrowser(id), "\(id)")
        #expect(gate.checkWindow(bundleID: id, title: nil, sensitivePane: false) == .skip("excluded"), "\(id)")
        #expect(gate.checkWindow(bundleID: id, title: "Private ideas", sensitivePane: false) == .skip("excluded"), "\(id)")
    }
    #expect(!PrivacyGate.isBrowser("com.apple.notes") && !PrivacyGate.isBrowser(""))
}

@Test func systemSettingsPrivacyPanesAreCutOutEvenWhenNotFocusedAndAnUnreadableTitleFailsClosed() {
    let gate = gate()
    let settings = "com.apple.systempreferences"
    for title in ["Privacy & Security", "Passwords", "Touch ID & Password", "Full Disk Access", "Device Control and Data Access"] {
        #expect(gate.hidesWindow(bundleID: settings, title: title), "\(title)")
        #expect(gate.checkWindow(bundleID: settings, title: title, sensitivePane: false) == .skip("excluded"), "\(title)")
    }
    #expect(gate.hidesWindow(bundleID: settings, title: nil))
    #expect(!gate.hidesWindow(bundleID: settings, title: "Wi-Fi"))
    #expect(!gate.hidesWindow(bundleID: "com.apple.notes", title: "Privacy & Security"))
}

@Test func protectedVideoIsRecognizedByAppOrByHostAndSubdomain() {
    #expect(ProtectedVideo.plays(bundleID: "com.apple.TV", url: nil))
    #expect(ProtectedVideo.plays(bundleID: "com.google.Chrome", url: "https://www.netflix.com/watch/1"))
    #expect(ProtectedVideo.plays(bundleID: "com.apple.Safari", url: "https://tv.apple.com/show"))
    #expect(!ProtectedVideo.plays(bundleID: "com.google.Chrome", url: "https://notnetflix.com/watch"))
    #expect(!ProtectedVideo.plays(bundleID: "com.google.Chrome", url: "https://example.com/netflix.com"))
    #expect(!ProtectedVideo.plays(bundleID: "com.google.Chrome", url: nil))
    #expect(!ProtectedVideo.plays(bundleID: "com.apple.notes", url: "not a url"))
}

// MARK: Redaction

private let redactor = Redactor(redactEmails: false)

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

@Test func emailsAreRedactedOnlyOnRequest() {
    #expect(redactor.redact("mail me@example.com") == "mail me@example.com")
    #expect(Redactor(redactEmails: true).redact("mail me.x+y@sub.example.co.uk, ok") == "mail [redacted], ok")
}

@Test func ordinaryTextIsUntouchedAndEmptyIsSafe() {
    let text = "Meeting at 10:30 on 2026-11-05, room 4021. Total $1,234.56"
    #expect(redactor.redact(text) == text)
    #expect(redactor.redact("") == "")
}

// MARK: Segment text and chunk timing

@Test func segmentTextStoresChangesOnceAndKeepsDistinctLines() {
    var text = SegmentText()
    #expect(text.add("alpha\nbeta") == "alpha\nbeta")
    #expect(text.add("alpha\nbeta") == nil)
    #expect(text.add("alpha\ngamma") == "alpha\ngamma")
    #expect(text.add("alpha\nbeta") == "alpha\nbeta")
    #expect(text.add("") == nil)
    #expect(text.digest == "alpha\nbeta\ngamma")
}

@Test func theDigestStopsGrowingAtTheStoreLimit() {
    var text = SegmentText()
    for index in 0..<1_000 { _ = text.add("line number \(index) with some words") }
    #expect(text.digest.count < TimelineStore.digestLimit + 100)
}

@Test func presentationTimesStartAtZeroAndNeverRepeat() {
    let times = [t0, t0 + 0.0004, t0, t0 + 3.2, t0 + 3.2, t0 + 10]
    let ms = ChunkEncoder.presentationTimes(times)
    #expect(ms == [0, 1, 2, 3200, 3201, 10_000])
    #expect(zip(ms, ms.dropFirst()).allSatisfy { $0 < $1 })
    #expect(ChunkEncoder.presentationTimes([]).isEmpty)
}

@Test func theBitrateScalesWithPixelsInsideItsRange() {
    let cadence = CaptureCadence.standard
    #expect(ChunkEncoder.bitrate(width: 10, height: 10, cadence: cadence) == cadence.bitrateRange.lowerBound)
    #expect(ChunkEncoder.bitrate(width: 1920, height: 1080, cadence: cadence) == 1_036_800)
    #expect(ChunkEncoder.bitrate(width: 20_000, height: 20_000, cadence: cadence) == cadence.bitrateRange.upperBound)
}
