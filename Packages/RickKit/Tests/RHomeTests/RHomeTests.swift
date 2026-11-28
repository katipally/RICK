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

@MainActor @Test func prepareTightensAnOpenHomeAndConfigFilesAreOwnerOnly() throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try FileManager.default.createDirectory(at: home.logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.root.path)
    try home.prepare()
    for folder in [home.root, home.logs, home.data, home.history, home.memory] {
        #expect(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700, "\(folder.lastPathComponent)")
    }
    let settings = settingsFile(home)
    settings.start()
    try settings.update { $0.longJobMinutes = 5 }
    #expect(try FileManager.default.attributesOfItem(atPath: home.settings.path)[.posixPermissions] as? Int == 0o600)
}

@Test func settingsDecodeUsesDefaultsForMissingKeys() throws {
    let partial = try RickSettings.decode(Data(#"{"long_job_minutes": 5}"#.utf8))
    var expected = RickSettings()
    expected.longJobMinutes = 5
    #expect(partial == expected)
    #expect(try RickSettings.decode(Data("{}".utf8)) == RickSettings())
    #expect(throws: DecodingError.self) { try RickSettings.decode(Data("[]".utf8)) }
}

@Test func aKeyOfTheWrongTypeOrOutOfRangeOnlyAffectsItself() throws {
    let s = try RickSettings.decode(Data(#"{"voice_enabled":false,"approval_mode":7,"model":7,"proactive":{"enabled":"no","quiet_hours":true},"fan_out_limit":0,"long_job_minutes":999999}"#.utf8))
    #expect(!s.voiceEnabled && s.approvalMode == .askOnce && s.model == nil)
    #expect(s.proactive.enabled && s.proactive.quietHours)
    #expect(s.fanOutLimit == 1 && s.longJobMinutes == 1440)
}

@Test func frontContextStartsOffOnANewInstallAndRoundTripsAsSnakeCase() throws {
    #expect(!RickSettings().frontContext, "a new install has no settings file and shares nothing until setup asks")
    let fresh = try RickSettings().encoded()
    #expect(String(decoding: fresh, as: UTF8.self).contains("\"front_context\" : false"), "the first write stores the choice")
    #expect(try !RickSettings.decode(fresh).frontContext)
    var on = RickSettings()
    on.frontContext = true
    #expect(try RickSettings.decode(on.encoded()).frontContext)
}

@Test func frontContextIsOffUnlessTheFileSaysOn() throws {
    #expect(try !RickSettings.decode(Data(#"{"voice_key": "fn"}"#.utf8)).frontContext, "a hand-written or trimmed file never turns sharing on")
    #expect(try !RickSettings.decode(Data("{}".utf8)).frontContext)
    #expect(try !RickSettings.decode(Data(#"{"front_context": false}"#.utf8)).frontContext)
    #expect(try RickSettings.decode(Data(#"{"front_context": true}"#.utf8)).frontContext, "an install that has the key keeps its value")
    #expect(try !RickSettings.decode(Data(#"{"front_context": "yes"}"#.utf8)).frontContext, "a value of the wrong type is not consent")
}

@Test func theCommandLineToolIsUnansweredUntilThePersonAnswers() throws {
    #expect(RickSettings().commandLineTool == nil)
    #expect(try RickSettings.decode(Data("{}".utf8)).commandLineTool == nil)
    var yes = RickSettings()
    yes.commandLineTool = true
    let data = try yes.encoded()
    #expect(String(decoding: data, as: UTF8.self).contains("\"command_line_tool\" : true"))
    #expect(try RickSettings.decode(data).commandLineTool == true)
    #expect(try RickSettings.decode(Data(#"{"command_line_tool": false}"#.utf8)).commandLineTool == false)
}

@Test func cancelWindowDefaultsOnAndRoundTripsAsSnakeCase() throws {
    #expect(try RickSettings.decode(Data("{}".utf8)).cancelWindow)
    var off = RickSettings()
    off.cancelWindow = false
    let data = try off.encoded()
    #expect(String(decoding: data, as: UTF8.self).contains("\"cancel_window\" : false"))
    #expect(try !RickSettings.decode(data).cancelWindow)
}

@Test func theModelIsNilUntilPickedAndAnOldRoutingFileSelectsNothing() throws {
    #expect(try RickSettings().model == nil && RickSettings.decode(Data("{}".utf8)).model == nil)
    for json in [#"{"model_chain":["google:gemini-3.8-flash"]}"#, #"{"route":"anthropic","fallback_to_local":true}"#, #"{"aux_models":{"fast":"local"},"helper_model":"local","image_route":"apple"}"#] {
        let old = try RickSettings.decode(Data(json.utf8))
        #expect(old.model == nil, "nothing is carried over: an older file is cleared at launch, not converted")
    }
    var chosen = RickSettings()
    chosen.model = "google:gemini-3.8-flash"
    #expect(try RickSettings.decode(chosen.encoded()).model == "google:gemini-3.8-flash")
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

@Test func spokenProgressDefaultsOnAndSurvivesAnOldFileWithUnknownKeys() throws {
    let old = try RickSettings.decode(Data(#"{"voice_enabled": true, "future_key": 1}"#.utf8))
    #expect(old.spokenProgress && old.speakTaskResults)
    #expect(String(decoding: try old.encoded(), as: UTF8.self).contains("\"future_key\" : 1"))
    var chosen = RickSettings()
    chosen.spokenProgress = false
    chosen.speakTaskResults = false
    #expect(try RickSettings.decode(chosen.encoded()) == chosen)
}

@Test func presenceTogglesDefaultOnAndRoundTripAsSnakeCase() throws {
    let old = try RickSettings.decode(Data(#"{"voice_enabled": true}"#.utf8))
    #expect(old.speakProactive)
    var chosen = RickSettings()
    chosen.speakProactive = false
    let data = try chosen.encoded()
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.contains("\"speak_proactive\" : false"))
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
    try file.update { $0.longJobMinutes = 15 }
    try "{ broken".write(to: home.settings, atomically: true, encoding: .utf8)
    file.reload()
    #expect(file.value.longJobMinutes == 15)
    #expect(file.error?.contains("settings.json") == true)
    #expect(throws: (any Error).self) { try file.update { $0.longJobMinutes = 60 } }
    #expect(try String(contentsOf: home.settings, encoding: .utf8) == "{ broken")
    try #"{"long_job_minutes": 240}"#.write(to: home.settings, atomically: true, encoding: .utf8)
    file.reload()
    #expect(file.error == nil)
    #expect(file.value.longJobMinutes == 240)
}

@MainActor @Test func editorStyleReplacementReloadsLiveState() async throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    let file = settingsFile(home)
    var seen: [Int] = []
    file.onChange = { seen.append($0.longJobMinutes) }
    file.start()
    for minutes in [5, 60] {
        let staged = home.root.appendingPathComponent("staged.json")
        try Data(#"{"long_job_minutes": \#(minutes)}"#.utf8).write(to: staged)
        _ = try FileManager.default.replaceItemAt(home.settings, withItemAt: staged)
        for _ in 0..<100 where file.value.longJobMinutes != minutes { try await Task.sleep(for: .milliseconds(50)) }
        #expect(file.value.longJobMinutes == minutes)
    }
    try FileManager.default.removeItem(at: home.settings)
    try Data(#"{"long_job_minutes": 15}"#.utf8).write(to: home.settings)
    for _ in 0..<100 where file.value.longJobMinutes != 15 { try await Task.sleep(for: .milliseconds(50)) }
    #expect(seen == [5, 60, 15])
}

@MainActor @Test func everyWriterOfTheFileSignalsOneChangeAndAnUnchangedWriteSignalsNone() async throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    let file = settingsFile(home)
    file.start()
    var changes = file.changes().makeAsyncIterator()
    try file.update { $0.longJobMinutes = 15 }
    #expect(await changes.next() != nil, "a write from the app")
    try file.update { $0.longJobMinutes = 15 }
    try Data(#"{"long_job_minutes": 45}"#.utf8).write(to: home.settings)
    #expect(await changes.next() != nil, "an edit by hand, seen by the file watch, and not the unchanged write before it")
    #expect(file.value.longJobMinutes == 45)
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
    try file.update { $0.longJobMinutes = 7 }
    #expect(try RickSettings.decode(Data(contentsOf: home.settings)).longJobMinutes == 7)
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

@MainActor @Test func unknownTopLevelKeysSurviveEditsFromTheApp() throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    let hand = #"{"long_job_minutes": 5, "my_note": "keep me", "future": {"a": [1, 2.5, null], "b": true}, "customInstructions": "hi"}"#
    try hand.write(to: home.settings, atomically: true, encoding: .utf8)
    let file = settingsFile(home)
    file.start()
    try file.update { $0.longJobMinutes = 9 }

    let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: home.settings)) as? [String: Any])
    #expect(written["my_note"] as? String == "keep me")
    #expect((written["future"] as? [String: Any])?["b"] as? Bool == true)
    #expect(((written["future"] as? [String: Any])?["a"] as? [Any])?.count == 3)
    #expect(written["long_job_minutes"] as? Int == 9)
    // A camelCase spelling is not kept beside its snake_case one.
    #expect(written["customInstructions"] == nil)
    #expect(written["custom_instructions"] as? String == "hi")

    try file.update { $0.voiceEnabled = true }
    #expect((try JSONSerialization.jsonObject(with: Data(contentsOf: home.settings)) as? [String: Any])?["my_note"] as? String == "keep me")
}

@Test func keysThatDecodeToAKnownSettingAreNeverKeptBesideIt() throws {
    let hand = #"{"LONG_JOB_MINUTES": 7, "context_tokens_": true, "Model": "x"}"#
    let settings = try RickSettings.decode(Data(hand.utf8))
    #expect(settings.longJobMinutes == 7)
    let written = try #require(try JSONSerialization.jsonObject(with: settings.encoded()) as? [String: Any])
    // The first spelling is the same setting as long_job_minutes; the other two are different keys the app does not read.
    #expect(written["LONG_JOB_MINUTES"] == nil && written["long_job_minutes"] as? Int == 7)
    #expect(written["context_tokens_"] as? Bool == true && written["Model"] as? String == "x")
}

@Test func interpolatedTextIsPrivateUnlessMarkedPublicAndNumbersAreShown() {
    let secret = "sk-ant-api03-abcdefghijklmnop", typed = "my bank pin is 4821"
    let url = URL(string: "https://user:pw@example.com/a/b?token=abc#frag")!
    let message: RickLog.Message = "key \(secret), said \(typed), \(3) tools, ok \(true), \(1.5) s, model \("haiku", privacy: .public), url \(url, privacy: .public), raw \(url)"
    #expect(message.text == "key <private>, said <private>, 3 tools, ok true, 1.5 s, model haiku, url https://example.com/a/b, raw <private>")
    let optional: URL? = url
    #expect(("\(optional, privacy: .public)" as RickLog.Message).text == "https://example.com/a/b")
    #expect(("count \(7, privacy: .private)" as RickLog.Message).text == "count <private>")
}

// The recent error lines are the same text the file and the system log get. The sink itself is global, so this reads them instead of swapping it.
@Test func loggedLinesNeverHoldPrivateValuesEvenWhenBuiltAsAString() {
    let mark = RickLog.errorCount
    let transcript = "call mom about the lawyer", built = "built " + transcript
    RickLog.error("heard \(transcript) in \(2) parts")
    RickLog.error(built)
    let lines = RickLog.errors(since: mark)
    #expect(lines.contains { $0.hasSuffix("ERROR heard <private> in 2 parts") })
    #expect(lines.contains { $0.hasSuffix("ERROR <private>") })
    #expect(!lines.contains { $0.contains(transcript) })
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

@MainActor @Test func wrongTypedKeysAreResetAndReportedAsAWarningWithoutDiscardingTheFile() throws {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    try home.prepare()
    try #"{"voice_enabled":false,"approval_mode":7,"proactive":{"enabled":"no","quiet_hours":true}}"#.write(to: home.settings, atomically: true, encoding: .utf8)
    let file = settingsFile(home)
    file.reload()
    #expect(file.error == nil)
    #expect(!file.value.voiceEnabled && file.value.proactive.quietHours)
    #expect(file.warning == "Ignored invalid values for: approval_mode, proactive.enabled; using defaults.")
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

@Test func anErrorsKindIsItsTypeDomainAndCodeWithNoContent() {
    let kind = RickLog.kind(URLError(.notConnectedToInternet, userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://bank.test/?pin=1234")!]))
    #expect(kind == "URLError NSURLErrorDomain -1009" && !kind.contains("bank"))
    let line: RickLog.Message = "failed: \(URLError(.timedOut).localizedDescription) [\(RickLog.kind(URLError(.timedOut)), privacy: .public)]"
    #expect(line.text == "failed: <private> [URLError NSURLErrorDomain -1001]")
}
