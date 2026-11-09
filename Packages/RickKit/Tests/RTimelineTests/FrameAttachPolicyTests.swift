import Foundation
import RHome
import Testing
@testable import RTimeline

@Suite struct FrameAttachPolicyTests {
    private func frame(bundleID: String = "com.apple.TextEdit", app: String = "TextEdit", title: String = "Notes", text: String? = "hello") -> TimelineFrame {
        TimelineFrame(id: 1, segmentID: 1, time: .now, bundleID: bundleID, app: app, windowTitle: title, url: nil, text: text, width: 100, height: 100, image: .missing)
    }

    private func policy(excluded: [String] = [], sensitive: [String] = []) -> FrameAttachPolicy {
        var settings = RickSettings()
        settings.timelineExcludedApps = excluded
        settings.sensitiveApps = sensitive
        return FrameAttachPolicy(settings: settings, ownBundleID: "com.rick.app")
    }

    @Test func anOrdinaryFrameMayBeAttached() { #expect(policy().allows(frame())) }

    @Test func anAppExcludedSinceTheFrameWasKeptIsHidden() {
        #expect(!policy(excluded: ["com.apple.TextEdit"]).allows(frame()))
        #expect(!policy(sensitive: ["com.apple.TextEdit"]).allows(frame()))
    }

    @Test func aPasswordManagerAndAPrivateWindowAreHidden() {
        #expect(!policy().allows(frame(bundleID: "com.1password.1password", app: "1Password")))
        #expect(!policy().allows(frame(bundleID: "com.google.Chrome", app: "Chrome", title: "New Incognito Tab")))
    }

    @Test func aFrameWithMaskedTextIsHiddenBecauseItsPixelsStillShowIt() {
        #expect(!policy().allows(frame(text: "card [redacted] expires")))
    }

    @Test func storedWordsFollowTheSameRulesButMaskedTextIsFine() {
        #expect(policy().shows(bundleID: "com.apple.TextEdit", app: "TextEdit", windowTitle: "card [redacted] expires"))
        #expect(!policy(excluded: ["com.apple.TextEdit"]).shows(bundleID: "com.apple.TextEdit", app: "TextEdit", windowTitle: "Notes"))
        #expect(!policy().shows(bundleID: "com.google.Chrome", app: "Chrome", windowTitle: "New Incognito Tab"))
        #expect(!policy().shows(bundleID: "com.rick.app", app: "Rick", windowTitle: "Chat"))
    }
}
