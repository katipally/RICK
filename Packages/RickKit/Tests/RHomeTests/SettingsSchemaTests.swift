import Foundation
import Testing
@testable import RHome

/// Every key of the default settings file, `proactive.quiet_hours` for a nested one. An empty object is a map, so it counts as one key.
private func leaves(_ object: [String: Any], prefix: String = "") -> Set<String> {
    Set(object.flatMap { key, value -> [String] in
        let path = prefix + key
        guard let nested = value as? [String: Any], !nested.isEmpty else { return [path] }
        return Array(leaves(nested, prefix: path + "."))
    })
}

private func defaults() throws -> [String: Any] { try JSONSerialization.jsonObject(with: RickSettings().encoded()) as? [String: Any] ?? [:] }

@Test func everySettingsKeyHasARowInTheSchema() throws {
    let rows = Set(SettingsSchema.all.map(\.key))
    #expect(rows.count == SettingsSchema.all.count, "a key is listed twice")
    let topLevel = Set(RickSettings.keyNames)
    for key in topLevel { #expect(rows.contains(key) || rows.contains { $0.hasPrefix(key + ".") }, "\(key) has no row in SettingsSchema: say who may change it") }
    for key in leaves(try defaults()) { #expect(rows.contains(key), "\(key) has no row in SettingsSchema: say who may change it") }
    let known = leaves(try defaults()).union(topLevel)
    for key in rows { #expect(known.contains(key), "\(key) is in SettingsSchema but not in RickSettings") }
}

@Test func theKeysThatGovernSafetyAreNeverOpenToAChat() {
    let guarded = ["always_allow", "approval_mode", "scripts_may_answer_approvals", "app_control", "cloud_consent", "sentinel_mode", "sentinel_allow", "sentinel_block", "shell_sandbox",
                   "browser_engine", "browser_consent", "browser_extension", "cloud_base_urls", "sources.cloud", "onboarding_completed",
                   "spend_monthly_cap", "background_model", "safari_connector", "phone.can_view", "phone.can_control", "phone.can_approve"]
    for key in guarded { #expect(SettingsSchema.byKey[key]?.gate == .locked, "\(key)") }
    for spec in SettingsSchema.all { #expect(!SettingsSchema.looksSecret(spec.key), "\(spec.key) reads like a secret") }
}

@Test func everyReadableRowWritesBackItsOwnValue() throws {
    let start = RickSettings()
    for spec in SettingsSchema.all where spec.kind != .object {
        guard let value = spec.read(from: start) else { #expect(["browser_consent", "model", "command_line_tool"].contains(spec.key), "\(spec.key) has no value to write back"); continue }
        #expect(try spec.write(value, into: start) == start, "\(spec.key)")
    }
}

@Test func aWrittenValueLandsOnItsKeyAndNothingElse() throws {
    let start = RickSettings()
    let quiet = try #require(SettingsSchema.byKey["proactive.quiet_hours"])
    let next = try quiet.write(.bool(true), into: start)
    #expect(next.proactive.quietHours && !start.proactive.quietHours)
    var expected = start
    expected.proactive.quietHours = true
    #expect(next == expected)
    #expect(try #require(SettingsSchema.byKey["fan_out_limit"]).write(.int(12), into: start).fanOutLimit == 12)
    #expect(try #require(SettingsSchema.byKey["model"]).write(.text("anthropic:claude-sonnet-5-5"), into: start).model == "anthropic:claude-sonnet-5-5")
    #expect(try #require(SettingsSchema.byKey["cloud_base_urls"]).write(.map(["custom": "http://localhost:1/v1"]), into: start).cloudBaseURLs == ["custom": "http://localhost:1/v1"])
    #expect(try #require(SettingsSchema.byKey["voice_dictionary"]).write(.list(["Kubernetes"]), into: start).voiceDictionary == ["Kubernetes"])
    #expect(try #require(SettingsSchema.byKey["proactive.volume"]).write(.text("low"), into: start).proactive.volume == .low)
}

@Test func valuesAreCheckedAgainstTheirKind() throws {
    let flag = try #require(SettingsSchema.byKey["auto_open_on_answer"]), count = try #require(SettingsSchema.byKey["fan_out_limit"])
    let pick = try #require(SettingsSchema.byKey["proactive.volume"]), items = try #require(SettingsSchema.byKey["voice_dictionary"]), table = try #require(SettingsSchema.byKey["cloud_base_urls"])
    #expect(try flag.parse(" On ") == .bool(true) && flag.parse("no") == .bool(false))
    #expect(throws: SettingProblem.self) { try flag.parse("maybe") }
    #expect(try count.parse("9") == .int(9))
    #expect(throws: SettingProblem.self) { try count.parse("100") }
    #expect(throws: SettingProblem.self) { try count.parse("fast") }
    #expect(try pick.parse("HIGH") == .text("high"))
    #expect(throws: SettingProblem.self) { try pick.parse("loud") }
    #expect(try items.parse("a, b,a,,c") == .list(["a", "b", "c"]) && items.parse(#"["x","y"]"#) == .list(["x", "y"]))
    #expect(throws: SettingProblem.self) { try items.parse((0...100).map(String.init).joined(separator: ",")) }
    #expect(try table.parse(#"{"custom":"http://localhost:1/v1"}"#) == .map(["custom": "http://localhost:1/v1"]))
    #expect(throws: SettingProblem.self) { try table.parse("custom=x") }
    #expect(throws: SettingProblem.self) { try SettingSpec("shape", .object, "A shape this tool does not edit.").parse("[]") }
}

@Test func onlyTheRightChangesAsk() throws {
    let free = try #require(SettingsSchema.byKey["auto_open_on_answer"]), onlyOn = try #require(SettingsSchema.byKey["front_context"]), always = try #require(SettingsSchema.byKey["custom_instructions"])
    #expect(!free.confirms(.bool(true)) && !free.confirms(.bool(false)))
    #expect(onlyOn.confirms(.bool(true)) && !onlyOn.confirms(.bool(false)))
    #expect(always.confirms(.text("x")))
}

@Test func searchMatchesEveryWordInTheKeyOrItsDescription() {
    #expect(SettingsSchema.search("quiet hours").contains { $0.key == "proactive.quiet_hours" })
    #expect(SettingsSchema.search("undo retention").map(\.key) == ["undo_retention_days"])
    #expect(SettingsSchema.search("").count == SettingsSchema.all.count)
    #expect(SettingsSchema.search("zzzz").isEmpty)
}

@Test func everyKindRefusesInputThatIsHugeNonNumericOrMalformed() throws {
    func spec(_ kind: (SettingSpec.Kind) -> Bool) throws -> SettingSpec { try #require(SettingsSchema.all.first { kind($0.kind) && $0.gate != .locked }) }
    let int = try spec { if case .int = $0 { true } else { false } }
    for text in ["NaN", "Infinity", "-Infinity", "1e3", "99999999999999999999999", "-1", "١٢", "0x10", "1.5", "", String(repeating: "9", count: 100_000)] { #expect(throws: SettingProblem.self, "\(int.key) \(text.prefix(12))") { try int.parse(text) } }
    let text = try spec { if case .text = $0 { true } else { false } }
    #expect(throws: SettingProblem.self) { try text.parse(String(repeating: "a", count: 200_000)) }
    #expect(throws: SettingProblem.self, "one grapheme of endless combining marks is still bytes") { try text.parse("e" + String(repeating: "\u{0301}", count: 5_000)) }
    let list = try spec { if case .list = $0 { true } else { false } }
    #expect(throws: SettingProblem.self) { try list.parse("[broken") }
    #expect(throws: SettingProblem.self, "an array that is not text") { try list.parse("[1, 2]") }
    #expect(throws: SettingProblem.self) { try list.parse(String(repeating: "word,", count: 40_000)) }
    #expect(throws: SettingProblem.self) { try list.parse(String(repeating: "x", count: 9_000)) }
    #expect(try list.parse("[\"a\", \"a\", \"é\"]") == .list(["a", "é"]))
    for spec in SettingsSchema.all { #expect(throws: SettingProblem.self) { try spec.parse(String(repeating: "z", count: 70_000)) } }
}

@Test func searchNeverListsAKeyThatLooksLikeASecret() {
    #expect(SettingsSchema.search("").allSatisfy { !SettingsSchema.looksSecret($0.key) })
    #expect(SettingsSchema.looksSecret("Sources.API_KEY") && SettingsSchema.looksSecret("voice.TOKEN_x"))
}

@Test func aValueShownToTheModelNeverCarriesAUrlsCredentialsQueryOrFragment() {
    let shown = SettingValue.map(["anthropic": "https://me:pw@api.example.com:8443/v1/messages?key=abc123#access_token=zzz", "local": "http://localhost:11434"]).display
    #expect(shown == "anthropic=https://…@api.example.com:8443/v1/messages?…#…, local=http://localhost:11434")
    #expect(SettingValue.text("use https://a:b@host/p?token=t and http://other.test/x").display == "use https://…@host/p?… and http://other.test/x")
    #expect(SettingValue.list(["https://u:p@one.test/?k=v", "plain"]).display == "https://…@one.test/?…, plain")
    #expect(SettingValue.text("a password@home is not a url").display == "a password@home is not a url")
    #expect(SettingValue.text("https://u:p@ss@host/path").display == "https://…@host/path", "a password that holds an @ leaks no part of itself")
    let tail = "https://x:y@host/p?q=1".redactingURLSecrets
    #expect(!tail.contains("x:y") && !tail.contains("q=1"))
}
