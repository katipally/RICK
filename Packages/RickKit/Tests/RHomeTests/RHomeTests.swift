import Foundation
import Testing
@testable import RHome

private func tempHome() -> RickHome {
    RickHome(root: FileManager.default.temporaryDirectory.appendingPathComponent("rick-home-\(UUID().uuidString)", isDirectory: true))
}

@MainActor
private func settingsFile(_ home: RickHome) -> ConfigFile<RickSettings> {
    ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
}

@Test func prepareCreatesEveryFolderAndEnvironmentOverridesRoot() throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    try home.prepare()
    for folder in [home.skills, home.memory, home.models, home.logs, home.data, home.attachments, home.history, home.timeline, home.meetings] {
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }
    #expect(try FileManager.default.attributesOfItem(atPath: home.timeline.path)[.posixPermissions] as? Int == 0o700)
    #expect(try FileManager.default.attributesOfItem(atPath: home.meetings.path)[.posixPermissions] as? Int == 0o700)
    #expect(RickHome.resolved(environment: ["RICK_HOME": home.root.path]) == home)
    #expect(RickHome.resolved(environment: [:]).root.path == NSHomeDirectory() + "/.rick")
    #expect(home.relativePath(home.attachments) == "data/attachments")
    #expect(home.relativePath(home.history.appendingPathComponent("a.jsonl")) == "history/a.jsonl")
    #expect(RickHome.resolved(environment: ["RICK_HOME": "~/elsewhere"]).root.path == NSHomeDirectory() + "/elsewhere")
}

@Test func settingsDecodeUsesDefaultsForMissingKeys() throws {
    let partial = try RickSettings.decode(Data(#"{"session_gap_minutes": 5}"#.utf8))
    var expected = RickSettings()
    expected.sessionGapMinutes = 5
    #expect(partial == expected)
    #expect(try RickSettings.decode(Data("{}".utf8)) == RickSettings())
    #expect(throws: DecodingError.self) { try RickSettings.decode(Data(#"{"session_gap_minutes": "soon"}"#.utf8)) }
}

@Test func theRealPointerSettingDefaultsOnReadsBothSpellingsAndRoundTripsAsSnakeCase() throws {
    #expect(try RickSettings.decode(Data("{}".utf8)).computerRealPointer)
    #expect(try !RickSettings.decode(Data(#"{"computer_real_pointer": false}"#.utf8)).computerRealPointer)
    #expect(try !RickSettings.decode(Data(#"{"computerRealPointer": false}"#.utf8)).computerRealPointer)
    var off = RickSettings()
    off.computerRealPointer = false
    let data = try off.encoded()
    #expect(String(decoding: data, as: UTF8.self).contains("\"computer_real_pointer\" : false"))
    #expect(try !RickSettings.decode(data).computerRealPointer)
}

@Test func voiceSettingsDefaultOffAndRoundTripAsSnakeCase() throws {
    let defaults = try RickSettings.decode(Data("{}".utf8))
    #expect(!defaults.voiceEnabled && defaults.voiceKey == "option")
    var chosen = RickSettings()
    chosen.voiceEnabled = true
    chosen.voiceKey = "fn"
    let data = try chosen.encoded()
    #expect(String(decoding: data, as: UTF8.self).contains("\"voice_key\" : \"fn\""))
    #expect(try RickSettings.decode(data) == chosen)
}

@Test func handsFreeVoiceSettingsDefaultClampAndRoundTripFromAnOldFile() throws {
    let old = try RickSettings.decode(Data(#"{"voice_enabled": true, "future_key": 1}"#.utf8))
    #expect(!old.handsFreeEnabled && old.handsFreeTrigger == "tap" && old.endpointMs == 850)
    #expect(old.conversationWindowSeconds == 6 && old.spokenProgress && old.speakTaskResults)
    #expect(String(decoding: try old.encoded(), as: UTF8.self).contains("\"future_key\" : 1"))
    let extremes = try RickSettings.decode(Data(#"{"endpoint_ms": 5, "conversation_window_seconds": 99}"#.utf8))
    #expect(extremes.endpointMs == 500 && extremes.conversationWindowSeconds == 15)
    let low = try RickSettings.decode(Data(#"{"endpoint_ms": 9000, "conversation_window_seconds": 0}"#.utf8))
    #expect(low.endpointMs == 2000 && low.conversationWindowSeconds == 3)
    var chosen = RickSettings()
    chosen.handsFreeEnabled = true
    chosen.handsFreeTrigger = "ctrl+opt+space"
    chosen.endpointMs = 1200
    chosen.conversationWindowSeconds = 10
    chosen.spokenProgress = false
    chosen.speakTaskResults = false
    let data = try chosen.encoded()
    #expect(String(decoding: data, as: UTF8.self).contains("\"hands_free_trigger\" : \"ctrl+opt+space\""))
    #expect(try RickSettings.decode(data) == chosen)
}

@Test func wakeWordAndBargeInDefaultOffAndRoundTripAsSnakeCase() throws {
    let old = try RickSettings.decode(Data(#"{"voice_enabled": true}"#.utf8))
    #expect(!old.wakeWordEnabled && !old.bargeInEnabled)
    var chosen = RickSettings()
    chosen.wakeWordEnabled = true
    chosen.bargeInEnabled = true
    let data = try chosen.encoded()
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.contains("\"wake_word_enabled\" : true") && text.contains("\"barge_in_enabled\" : true"))
    #expect(try RickSettings.decode(data) == chosen)
}

@Test func autoOpenOnAnswerDefaultsOffAndRoundTripsAsSnakeCase() throws {
    #expect(try !RickSettings.decode(Data("{}".utf8)).autoOpenOnAnswer)
    var on = RickSettings()
    on.autoOpenOnAnswer = true
    let data = try on.encoded()
    #expect(String(decoding: data, as: UTF8.self).contains("\"auto_open_on_answer\" : true"))
    #expect(try RickSettings.decode(data) == on)
}

@Test func fileSearchSettingsDefaultAndRoundTripAsSnakeCase() throws {
    #expect(try RickSettings.decode(Data("{}".utf8)).searchInsideFiles)
    var chosen = RickSettings()
    chosen.searchInsideFiles = false
    let text = String(decoding: try chosen.encoded(), as: UTF8.self)
    #expect(text.contains("\"search_inside_files\" : false"))
    #expect(try RickSettings.decode(Data(text.utf8)) == chosen)
}

@Test func anOldSettingsFileWithSandboxAndSpotlightKeysStillLoadsAndDropsThemOnRewrite() throws {
    let old = #"{"shell_sandbox": true, "spotlight_index": true, "sandbox_enabled": true, "sandbox_image": "x", "sandbox_max_vms": 2, "sandbox_keep_vms": true, "sandbox_lume_url": "http://localhost:7777", "sandbox_shared_folder": "/tmp", "voice_key": "fn"}"#
    let loaded = try RickSettings.decode(Data(old.utf8))
    let rewritten = String(decoding: try loaded.encoded(), as: UTF8.self)
    #expect(rewritten.contains("\"voice_key\" : \"fn\""))
    for gone in ["shell_sandbox", "spotlight_index", "sandbox"] { #expect(!rewritten.contains(gone), "\(gone) is dropped") }
}

@Test func anOldSettingsFileWithRetiredFileSearchKeysStillLoadsKeepsTheRestAndDropsThemOnRewrite() throws {
    let old = #"{"semantic_search": false, "index_on_battery": true, "content_folders": ["/Volumes/Work"], "search_inside_files": false, "voice_key": "fn", "custom_instructions": "be brief", "handwritten": 7, "model": "gone"}"#
    let loaded = try RickSettings.decode(Data(old.utf8))
    #expect(!loaded.searchInsideFiles && loaded.voiceKey == "fn" && loaded.customInstructions == "be brief")
    let rewritten = String(decoding: try loaded.encoded(), as: UTF8.self)
    #expect(rewritten.contains("handwritten") && rewritten.contains("\"voice_key\" : \"fn\""))
    for gone in ["semantic_search", "index_on_battery", "content_folders", "gone"] { #expect(!rewritten.contains(gone), "\(gone) is dropped") }
    let camel = try RickSettings.decode(Data(#"{"semanticSearch": true, "indexOnBattery": true, "contentFolders": []}"#.utf8)).encoded()
    #expect(!String(decoding: camel, as: UTF8.self).contains("emantic"))
    #expect(try RickSettings.decode(Data(rewritten.utf8)) == loaded)
}

@Test func browserConsentIsUnsetByDefaultAndRoundTripsByName() throws {
    #expect(try RickSettings.decode(Data("{}".utf8)).browserConsent == nil)
    var settings = RickSettings()
    settings.browserConsent = ["Google Chrome", "Brave Browser"]
    let text = String(decoding: try settings.encoded(), as: UTF8.self)
    #expect(text.contains("browser_consent"))
    #expect(try RickSettings.decode(Data(text.utf8)).browserConsent == ["Google Chrome", "Brave Browser"])
    settings.browserConsent = []
    #expect(try RickSettings.decode(settings.encoded()).browserConsent == [])
}

@MainActor @Test func atomicWriteRoundTripsAndLeavesNoTemporaryFiles() throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    let file = settingsFile(home)
    file.start()
    try file.update { $0.customInstructions = "be brief"; $0.disabledSkills = ["a", "b"] }
    let reopened = settingsFile(home)
    reopened.reload()
    #expect(reopened.value == file.value)
    #expect(reopened.value.customInstructions == "be brief")
    let text = try String(contentsOf: home.settings, encoding: .utf8)
    #expect(text.contains("\n  \"custom_instructions\" : \"be brief\""))
    #expect(try FileManager.default.contentsOfDirectory(atPath: home.root.path).filter { $0.hasPrefix("settings.json") } == ["settings.json"])
}

@MainActor @Test func invalidJSONKeepsLastGoodValueAndLeavesTheFileAlone() throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    let file = settingsFile(home)
    file.start()
    try file.update { $0.sessionGapMinutes = 15 }
    try "{ broken".write(to: home.settings, atomically: true, encoding: .utf8)
    file.reload()
    #expect(file.value.sessionGapMinutes == 15)
    #expect(file.error?.contains("settings.json") == true)
    #expect(throws: (any Error).self) { try file.update { $0.sessionGapMinutes = 60 } }
    #expect(try String(contentsOf: home.settings, encoding: .utf8) == "{ broken")
    try #"{"session_gap_minutes": 240}"#.write(to: home.settings, atomically: true, encoding: .utf8)
    file.reload()
    #expect(file.error == nil)
    #expect(file.value.sessionGapMinutes == 240)
}

@MainActor @Test func editorStyleReplacementReloadsLiveState() async throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    let file = settingsFile(home)
    var seen: [Int] = []
    file.onChange = { seen.append($0.sessionGapMinutes) }
    file.start()
    for minutes in [5, 60] {
        let staged = home.root.appendingPathComponent("staged.json")
        try Data(#"{"session_gap_minutes": \#(minutes)}"#.utf8).write(to: staged)
        _ = try FileManager.default.replaceItemAt(home.settings, withItemAt: staged)
        for _ in 0..<100 where file.value.sessionGapMinutes != minutes { try await Task.sleep(for: .milliseconds(50)) }
        #expect(file.value.sessionGapMinutes == minutes)
    }
    try FileManager.default.removeItem(at: home.settings)
    try Data(#"{"session_gap_minutes": 15}"#.utf8).write(to: home.settings)
    for _ in 0..<100 where file.value.sessionGapMinutes != 15 { try await Task.sleep(for: .milliseconds(50)) }
    #expect(seen == [5, 60, 15])
}

@Test func logRotatesPastTheLimit() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-log-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let log = folder.appendingPathComponent("rick.log")
    RickLog.append("first\n", to: log, limit: 10)
    RickLog.append("second\n", to: log, limit: 10)
    RickLog.append("third\n", to: log, limit: 10)
    #expect(try String(contentsOf: log, encoding: .utf8) == "third\n")
    #expect(try String(contentsOf: folder.appendingPathComponent("rick.log.1"), encoding: .utf8) == "first\nsecond\n")
}

@Test func concurrentLoggingLosesNoLines() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-log-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let log = folder.appendingPathComponent("rick.log")
    RickLog.use(file: log)
    await withTaskGroup(of: Void.self) { group in
        for worker in 0..<8 { group.addTask { for n in 0..<200 { RickLog.info("w\(worker) n\(n)") } } }
    }
    #expect(try String(contentsOf: log, encoding: .utf8).split(separator: "\n").filter { $0.contains(" INFO w") }.count == 1600)
}

@MainActor @Test func deletingAnInvalidFileClearsTheErrorSoTheAppCanRecreateIt() throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    let file = settingsFile(home)
    file.start()
    try "{ broken".write(to: home.settings, atomically: true, encoding: .utf8)
    file.reload()
    #expect(file.error != nil)
    try FileManager.default.removeItem(at: home.settings)
    file.reload()
    #expect(file.error == nil)
    try file.update { $0.sessionGapMinutes = 7 }
    #expect(try RickSettings.decode(Data(contentsOf: home.settings)).sessionGapMinutes == 7)
}

@Test func modelSettingsDecodeWithDefaultsAndOverrides() throws {
    let defaults = try RickSettings.decode(Data("{}".utf8))
    #expect(defaults.modelIdleMinutes == 10)
    let custom = try RickSettings.decode(Data(#"{"model": "old-model", "context_tokens": 8192, "model_idle_minutes": 3}"#.utf8))
    #expect(custom.modelIdleMinutes == 3)
    let text = String(decoding: try custom.encoded(), as: UTF8.self)
    #expect(text.contains("\"model_idle_minutes\"") && !text.contains("\"model\"") && !text.contains("\"context_tokens\""))
    #expect(try RickSettings.decode(Data(text.utf8)) == custom)
}

@Test func approvalModeDefaultsToAskOnceAndSurvivesARoundTrip() throws {
    #expect(try RickSettings.decode(Data("{}".utf8)).approvalMode == .askOnce)
    #expect(try RickSettings.decode(Data(#"{"approval_mode":"bogus"}"#.utf8)).approvalMode == .askOnce)
    let auto = try RickSettings.decode(Data(#"{"approval_mode":"auto"}"#.utf8))
    #expect(auto.approvalMode == .auto)
    let text = String(decoding: try auto.encoded(), as: UTF8.self)
    #expect(text.contains("\"approval_mode\" : \"auto\""))
    #expect(try RickSettings.decode(Data(text.utf8)) == auto)
}

@Test func removedComputerUseTogglesInOldSettingsFilesAreIgnored() throws {
    let old = #"{"computer_use_enabled":true,"visual_computer_use_enabled":true,"session_gap_minutes":15,"always_allow":["files.write"]}"#
    let settings = try RickSettings.decode(Data(old.utf8))
    #expect(settings.sessionGapMinutes == 15)
    #expect(settings.alwaysAllow == ["files.write"])
    let rewritten = String(decoding: try settings.encoded(), as: UTF8.self)
    #expect(!rewritten.contains("computer_use"))
    #expect(!rewritten.contains("visual"))
}

@MainActor @Test func unknownTopLevelKeysSurviveEditsFromTheApp() throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    let hand = #"{"session_gap_minutes": 5, "context_tokens": 4096, "my_note": "keep me", "future": {"a": [1, 2.5, null], "b": true}, "localReplyTokens": 300, "deep_mode": true, "computer_use_enabled": true}"#
    try hand.write(to: home.settings, atomically: true, encoding: .utf8)
    let file = settingsFile(home)
    file.start()
    try file.update { $0.sessionGapMinutes = 9 }

    let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: home.settings)) as? [String: Any])
    #expect(written["my_note"] as? String == "keep me")
    #expect((written["future"] as? [String: Any])?["b"] as? Bool == true)
    #expect(((written["future"] as? [String: Any])?["a"] as? [Any])?.count == 3)
    #expect(written["session_gap_minutes"] as? Int == 9)
    // A camelCase spelling is not kept beside its snake_case one, and retired keys are dropped.
    #expect(written["context_tokens"] == nil && written["localReplyTokens"] == nil && written["computer_use_enabled"] == nil && written["deep_mode"] == nil)
    #expect(written["local_reply_tokens"] as? Int == 300)

    try file.update { $0.voiceEnabled = true }
    #expect((try JSONSerialization.jsonObject(with: Data(contentsOf: home.settings)) as? [String: Any])?["my_note"] as? String == "keep me")
}

@Test func keysThatDecodeToAKnownSettingAreNeverKeptBesideIt() throws {
    let hand = #"{"SESSION_GAP_MINUTES": 7, "context_tokens_": true, "Model": "x"}"#
    let settings = try RickSettings.decode(Data(hand.utf8))
    #expect(settings.sessionGapMinutes == 7)
    let written = try #require(try JSONSerialization.jsonObject(with: settings.encoded()) as? [String: Any])
    // The first spelling is the same setting as session_gap_minutes; the other two are different keys the app does not read.
    #expect(written["SESSION_GAP_MINUTES"] == nil && written["session_gap_minutes"] as? Int == 7)
    #expect(written["context_tokens_"] as? Bool == true && written["Model"] as? String == "x")
}

@Test func errorsLoggedAfterAMarkAreReadBackAndOtherLevelsAreNot() {
    let mark = RickLog.errorCount
    RickLog.error("marker failure one")
    RickLog.info("marker info")
    RickLog.fault("marker failure two")
    let lines = RickLog.errors(since: mark)
    #expect(lines.filter { $0.hasSuffix("marker failure one") }.count == 1)
    #expect(lines.filter { $0.hasSuffix("marker failure two") }.count == 1)
    #expect(!lines.contains { $0.contains("marker info") })
}

@Test func retentionSettingsDefaultClampAndRoundTrip() throws {
    let defaults = RickSettings()
    #expect(defaults.auditRetentionDays == 90 && defaults.undoRetentionDays == 30)
    let odd = try RickSettings.decode(Data(#"{"audit_retention_days": 0, "undo_retention_days": 99999}"#.utf8))
    #expect(odd.auditRetentionDays == 1 && odd.undoRetentionDays == 3650)
    var changed = RickSettings()
    changed.auditRetentionDays = 180
    #expect(try RickSettings.decode(changed.encoded()).auditRetentionDays == 180)
}

@Test func timelineSettingsDefaultOffClampAndRoundTrip() throws {
    let defaults = RickSettings()
    #expect(!defaults.timelineEnabled && !defaults.timelinePaused && !defaults.timelineRedactEmails && !defaults.timelineCloudAccess && defaults.timelineSiteIcons && defaults.timelineDigest)
    #expect(defaults.timelineRetentionDays == 14 && defaults.timelineExcludedApps.isEmpty)
    let odd = try RickSettings.decode(Data(#"{"timeline_retention_days": 0}"#.utf8))
    #expect(odd.timelineRetentionDays == 1)
    #expect(try RickSettings.decode(Data(#"{"timeline_retention_days": 9999}"#.utf8)).timelineRetentionDays == 365)
    var changed = RickSettings()
    changed.timelineEnabled = true
    changed.timelinePaused = true
    changed.timelineRetentionDays = 30
    changed.timelineExcludedApps = ["com.example.private"]
    changed.timelineRedactEmails = true
    changed.timelineCloudAccess = true
    changed.timelineSiteIcons = false
    changed.timelineDigest = false
    let data = try changed.encoded()
    let keys = Set((try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]).keys)
    #expect(keys.isSuperset(of: ["timeline_enabled", "timeline_paused", "timeline_retention_days", "timeline_excluded_apps", "timeline_redact_emails", "timeline_cloud_access", "timeline_site_icons", "timeline_digest"]))
    #expect(try RickSettings.decode(data) == changed)
}
