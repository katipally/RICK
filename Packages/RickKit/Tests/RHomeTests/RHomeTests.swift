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
    for folder in [home.skills, home.memory, home.models, home.logs, home.data, home.attachments, home.history, home.meetings] {
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }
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
    #expect(throws: DecodingError.self) { try RickSettings.decode(Data("[]".utf8)) }
}

@Test func aKeyOfTheWrongTypeOrOutOfRangeOnlyAffectsItself() throws {
    let s = try RickSettings.decode(Data(#"{"session_gap_minutes":"soon","voice_enabled":false,"approval_mode":7,"model_chain":"x","proactive":{"enabled":"no","quiet_hours":true},"fan_out_limit":0,"long_job_minutes":999999}"#.utf8))
    #expect(s.sessionGapMinutes == 0 && !s.voiceEnabled && s.approvalMode == .auto && s.modelChain == ["local"])
    #expect(s.proactive.enabled && s.proactive.quietHours)
    #expect(s.fanOutLimit == 1 && s.longJobMinutes == 1440)
}

@Test func frontContextDefaultsOnAndRoundTripsAsSnakeCase() throws {
    #expect(try RickSettings.decode(Data("{}".utf8)).frontContext)
    #expect(try !RickSettings.decode(Data(#"{"front_context": false}"#.utf8)).frontContext)
    var off = RickSettings()
    off.frontContext = false
    let data = try off.encoded()
    #expect(String(decoding: data, as: UTF8.self).contains("\"front_context\" : false"))
    #expect(try !RickSettings.decode(data).frontContext)
}

@Test func cancelWindowDefaultsOnAndRoundTripsAsSnakeCase() throws {
    #expect(try RickSettings.decode(Data("{}".utf8)).cancelWindow)
    var off = RickSettings()
    off.cancelWindow = false
    let data = try off.encoded()
    #expect(String(decoding: data, as: UTF8.self).contains("\"cancel_window\" : false"))
    #expect(try !RickSettings.decode(data).cancelWindow)
}

@Test(arguments: [
    (#"{"route":"local"}"#, ["local"]),
    (#"{"route":"local","fallback_to_local":false}"#, ["local"]),
    (#"{"route":"pcc"}"#, ["pcc", "local"]),
    (#"{"route":"pcc","fallback_to_local":true}"#, ["pcc", "local"]),
    (#"{"route":"pcc","fallback_to_local":false}"#, ["pcc"]),
    (#"{"route":"anthropic"}"#, ["anthropic", "local"]),
    (#"{"route":"anthropic","fallback_to_local":false}"#, ["anthropic"]),
    (#"{"route":"auto"}"#, ["auto", "local"]),
    (#"{"route":"auto","fallback_to_local":false}"#, ["auto"]),
    (#"{"fallback_to_local":false}"#, ["local"]),
    ("{}", ["local"]),
])
func anOldRouteBecomesAModelChain(json: String, chain: [String]) throws {
    #expect(try RickSettings.decode(Data(json.utf8)).modelChain == chain)
}

@Test(arguments: [
    (#"{"helper_model":"same"}"#, [String: String]()),
    (#"{"helper_model":"local"}"#, ["fast": "local"]),
    (#"{"helper_model":"anthropic:claude-haiku-5-5"}"#, ["fast": "anthropic:claude-haiku-5-5"]),
    (#"{"image_route":"same"}"#, [:]),
    (#"{"image_route":"apple"}"#, ["vision": "local"]),
    (#"{"image_route":"google"}"#, ["vision": "google"]),
    (#"{"helper_model":"pcc","image_route":"openrouter"}"#, ["fast": "pcc", "vision": "openrouter"]),
])
func anOldHelperAndImageRouteBecomeAuxModels(json: String, aux: [String: String]) throws {
    #expect(try RickSettings.decode(Data(json.utf8)).auxModels == aux)
}

@Test func theRoutingMigrationRunsOnlyWithoutAChainAndNeverWritesTheOldKeysBack() throws {
    let current = try RickSettings.decode(Data(#"{"model_chain":["google:gemini-3.8-flash"],"route":"anthropic","fallback_to_local":true,"image_route":"apple","my_note":1}"#.utf8))
    #expect(current.modelChain == ["google:gemini-3.8-flash"] && current.auxModels.isEmpty)
    let migrated = try RickSettings.decode(Data(#"{"route":"anthropic","helper_model":"local","image_route":"apple","fallback_to_local":true,"my_note":1}"#.utf8))
    let text = String(decoding: try migrated.encoded(), as: UTF8.self)
    for key in ["\"route\"", "fallback_to_local", "helper_model", "image_route"] { #expect(!text.contains(key), "\(key)") }
    #expect(text.contains("model_chain") && text.contains("aux_models") && text.contains("my_note"), "unknown keys are kept")
    #expect(try RickSettings.decode(migrated.encoded()) == migrated)
    #expect(try RickSettings.decode(Data(#"{"route":"anthropic"}"#.utf8)).modelChain == ["anthropic", "local"] && RickSettings().modelChain == ["local"])
}

@Test func appControlDefaultsOnIgnoresTheOldRealPointerValueAndRoundTripsAsSnakeCase() throws {
    #expect(try RickSettings.decode(Data("{}".utf8)).appControl)
    #expect(try !RickSettings.decode(Data(#"{"app_control": false}"#.utf8)).appControl)
    #expect(try RickSettings.decode(Data(#"{"computer_real_pointer": false}"#.utf8)).appControl)
    #expect(try RickSettings.decode(Data(#"{"computerRealPointer": false}"#.utf8)).appControl)
    #expect(try !RickSettings.decode(Data(#"{"computer_real_pointer": true, "app_control": false}"#.utf8)).appControl)
    var off = RickSettings()
    off.appControl = false
    let data = try off.encoded()
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.contains("\"app_control\" : false") && !text.contains("computer_real_pointer"))
    #expect(try !RickSettings.decode(data).appControl)
    #expect(try !String(decoding: RickSettings.decode(Data(#"{"computer_real_pointer": true}"#.utf8)).encoded(), as: UTF8.self).contains("computer_real_pointer"))
}

@Test func voiceSettingsDefaultOnAndRoundTripAsSnakeCase() throws {
    let defaults = try RickSettings.decode(Data("{}".utf8))
    #expect(defaults.voiceEnabled && defaults.voiceKey == "option")
    var chosen = RickSettings()
    chosen.voiceEnabled = false
    chosen.voiceKey = "fn"
    let data = try chosen.encoded()
    #expect(String(decoding: data, as: UTF8.self).contains("\"voice_key\" : \"fn\""))
    #expect(try RickSettings.decode(data) == chosen)
}

@Test func handsFreeVoiceSettingsDefaultClampAndRoundTripFromAnOldFile() throws {
    let old = try RickSettings.decode(Data(#"{"voice_enabled": true, "future_key": 1}"#.utf8))
    #expect(!old.handsFreeEnabled && old.handsFreeTrigger == "tap" && old.endpointMs == 850)
    #expect(old.conversationWindowSeconds == 8 && old.spokenProgress && old.speakTaskResults)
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

@Test func bargeInDefaultsOffAndRoundTripsAsSnakeCase() throws {
    let old = try RickSettings.decode(Data(#"{"voice_enabled": true}"#.utf8))
    #expect(!old.bargeInEnabled)
    #expect(!old.dictation.enabled && old.dictation.key.isEmpty)
    var chosen = RickSettings()
    chosen.bargeInEnabled = true
    let data = try chosen.encoded()
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.contains("\"barge_in_enabled\" : true"))
    #expect(try RickSettings.decode(data) == chosen)
}

@Test func presenceTogglesDefaultOnAndRoundTripAsSnakeCase() throws {
    let old = try RickSettings.decode(Data(#"{"voice_enabled": true}"#.utf8))
    #expect(old.cursorCompanion && old.speakProactive)
    var chosen = RickSettings()
    chosen.cursorCompanion = false
    chosen.speakProactive = false
    let data = try chosen.encoded()
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.contains("\"cursor_companion\" : false") && text.contains("\"speak_proactive\" : false"))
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
    #expect(try FileManager.default.contentsOfDirectory(atPath: home.root.path).filter { $0.hasPrefix("settings.json") && !$0.hasSuffix(".lock") } == ["settings.json"])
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

@MainActor @Test func everyWriterOfTheFileSignalsOneChangeAndAnUnchangedWriteSignalsNone() async throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    let file = settingsFile(home)
    file.start()
    var changes = file.changes().makeAsyncIterator()
    try file.update { $0.sessionGapMinutes = 15 }
    #expect(await changes.next() != nil, "a write from the app")
    try file.update { $0.sessionGapMinutes = 15 }
    try Data(#"{"session_gap_minutes": 45}"#.utf8).write(to: home.settings)
    #expect(await changes.next() != nil, "an edit by hand, seen by the file watch, and not the unchanged write before it")
    #expect(file.value.sessionGapMinutes == 45)
}

@Test func logRotatesPastTheLimit() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-log-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let log = folder.appendingPathComponent("rick.log")
    let sink = RickLog.Sink(url: log, limit: 50)
    for word in ["first", "second", "third"] { sink.appendNow("INFO", word, at: .now) }
    let current = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
    #expect(current.count == 1 && current[0].hasSuffix(" INFO third"))
    #expect(try String(contentsOf: folder.appendingPathComponent("rick.log.1"), encoding: .utf8).split(separator: "\n").map { $0.split(separator: " ").last } == ["first", "second"])
}

@Test func logReopensWhenAnotherProcessRotatedIt() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-log-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let log = folder.appendingPathComponent("rick.log")
    let sink = RickLog.Sink(url: log, limit: 1_000_000)
    sink.appendNow("INFO", "before", at: .now)
    try FileManager.default.moveItem(at: log, to: folder.appendingPathComponent("rick.log.1"))
    sink.appendNow("INFO", "after", at: .now)
    #expect(try String(contentsOf: log, encoding: .utf8).hasSuffix(" INFO after\n"))
    #expect(try String(contentsOf: folder.appendingPathComponent("rick.log.1"), encoding: .utf8).hasSuffix(" INFO before\n"))
}

@Test func batchedLinesReachTheFileOnFlushInOrder() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-log-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let log = folder.appendingPathComponent("rick.log")
    let sink = RickLog.Sink(url: log, limit: 1_000_000)
    for n in 0..<5 { sink.append("INFO", "n\(n)", at: .now) }
    sink.flush()
    #expect(try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map { $0.split(separator: " ").last } == ["n0", "n1", "n2", "n3", "n4"])
    #expect((try FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as? Int) == 0o600)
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
    RickLog.flush()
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

@Test func retiredModelAndVoiceKeysAreDroppedOnRewrite() throws {
    let custom = try RickSettings.decode(Data(#"{"model": "old-model", "context_tokens": 8192, "model_idle_minutes": 3, "local_reply_tokens": 256, "wake_word_enabled": true, "natural_voice": true, "session_gap_minutes": 5}"#.utf8))
    let text = String(decoding: try custom.encoded(), as: UTF8.self)
    for key in ["model", "context_tokens", "model_idle_minutes", "local_reply_tokens", "wake_word_enabled", "natural_voice"] { #expect(!text.contains("\"\(key)\"")) }
    #expect(text.contains("\"session_gap_minutes\" : 5"))
    #expect(try RickSettings.decode(Data(text.utf8)) == custom)
}

@Test func approvalModeDefaultsToAutoAndSurvivesARoundTrip() throws {
    #expect(try RickSettings.decode(Data("{}".utf8)).approvalMode == .auto)
    #expect(try RickSettings.decode(Data(#"{"approval_mode":"bogus"}"#.utf8)).approvalMode == .auto)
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
    let hand = #"{"session_gap_minutes": 5, "context_tokens": 4096, "my_note": "keep me", "future": {"a": [1, 2.5, null], "b": true}, "customInstructions": "hi", "deep_mode": true, "computer_use_enabled": true}"#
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
    #expect(written["context_tokens"] == nil && written["customInstructions"] == nil && written["computer_use_enabled"] == nil && written["deep_mode"] == nil)
    #expect(written["custom_instructions"] as? String == "hi")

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

@Test func retiredTimelineKeysDecodeAndAreDroppedOnRewrite() throws {
    let old = Data(#"{"timeline_enabled": true, "timeline_retention_days": 30, "timeline_power_profile": "saver", "meetings_enabled": true, "proactive": {"screen_memory": false}}"#.utf8)
    let settings = try RickSettings.decode(old)
    #expect(settings.meetingsEnabled)
    let keys = Set((try JSONSerialization.jsonObject(with: settings.encoded()) as? [String: Any] ?? [:]).keys)
    #expect(keys.isDisjoint(with: ["timeline_enabled", "timeline_retention_days", "timeline_power_profile"]))
}

@MainActor @Test func wrongTypedKeysAreResetAndReportedAsAWarningWithoutDiscardingTheFile() throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    try #"{"session_gap_minutes":"soon","voice_enabled":false,"approval_mode":7,"proactive":{"enabled":"no","quiet_hours":true}}"#.write(to: home.settings, atomically: true, encoding: .utf8)
    let file = settingsFile(home)
    file.reload()
    #expect(file.error == nil)
    #expect(!file.value.voiceEnabled && file.value.proactive.quietHours)
    #expect(file.warning == "Ignored invalid values for: session_gap_minutes, approval_mode, proactive.enabled; using defaults.")
    try #"{"voice_enabled":false}"#.write(to: home.settings, atomically: true, encoding: .utf8)
    file.reload()
    #expect(file.warning == nil)
}

@MainActor @Test func anUpdateClearsTheWarningBecauseTheRewriteRepairsTheKeys() throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    try #"{"fan_out_limit":"many"}"#.write(to: home.settings, atomically: true, encoding: .utf8)
    let file = settingsFile(home)
    file.reload()
    #expect(file.warning != nil)
    try file.update { $0.customInstructions = "x" }
    #expect(file.warning == nil)
    file.reload()
    #expect(file.warning == nil)
}

@MainActor @Test func anUpdateStillWritesWhenAnotherProcessHoldsTheLockPastTheTimeout() throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    let file = settingsFile(home)
    file.start()
    file.lockTimeout = .milliseconds(50)
    let fd = open(home.settings.path + ".lock", O_RDWR | O_CREAT, 0o600)
    defer { close(fd) }
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    try file.update { $0.customInstructions = "held" }
    #expect(try RickSettings.decode(Data(contentsOf: home.settings)).customInstructions == "held")
}

@MainActor @Test func anUpdateTakesALockThatIsReleasedWhileItWaits() throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    let file = settingsFile(home)
    file.start()
    let fd = open(home.settings.path + ".lock", O_RDWR | O_CREAT, 0o600)
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) { close(fd) }
    try file.update { $0.customInstructions = "waited" }
    #expect(try RickSettings.decode(Data(contentsOf: home.settings)).customInstructions == "waited")
}

@MainActor @Test func anUpdateTakesAndReleasesTheLock() throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    let file = settingsFile(home)
    file.start()
    try file.update { $0.customInstructions = "a" }
    let fd = open(home.settings.path + ".lock", O_RDWR)
    defer { close(fd) }
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
}

@Test func outOfSpaceErrorsBecomeAReadableMessage() {
    let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
    let cocoa = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError, userInfo: [NSUnderlyingErrorKey: posix])
    #expect(DiskFull.matches(posix) && DiskFull.matches(cocoa))
    #expect(!DiskFull.matches(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
    #expect((DiskFull.mapped(cocoa, saving: "settings.json") as? DiskFullError)?.errorDescription == "Disk is full: Rick couldn't save settings.json. Free some space and try again.")
}
