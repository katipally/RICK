@testable import Rick
import Foundation
import RChat
import RHome
import RModels
import RStore
import RTools
import XCTest

@MainActor
final class SelfControlTests: XCTestCase {
    private func makeCore() throws -> (RickCore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-self-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        core.screenHint = { "" }
        return (core, root)
    }

    private func spec(_ key: String) throws -> SettingSpec { try XCTUnwrap(SettingsSchema.byKey[key]) }

    func testAPlainWriteReachesTheFileAndRunsTheChangeHook() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        var hooked: [Bool] = []
        core.settingsFile.onChange = { hooked.append($0.proactive.quietHours) }
        let control = RickSelfControl(core: core)
        try await control.apply(spec("proactive.quiet_hours"), .bool(true))
        XCTAssertTrue(core.settingsFile.value.proactive.quietHours)
        XCTAssertEqual(hooked, [true])
        let onDisk = try RickSettings.decode(Data(contentsOf: core.home.settings))
        XCTAssertTrue(onDisk.proactive.quietHours)
        try await control.apply(spec("proactive.quiet_hours"), .bool(false))
        XCTAssertFalse(core.settingsFile.value.proactive.quietHours)
    }

    func testTheModelChainGoesThroughItsSetterAndASlotKeepsTheOthers() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let control = RickSelfControl(core: core)
        try await control.apply(spec("model_chain"), .list(["pcc", "local", "not-a-route"]))
        XCTAssertEqual(core.settingsFile.value.modelChain, ["pcc", "local"], "a line that names nothing is dropped, as in Settings")
        try await control.apply(spec("aux_models"), .map(["fast": "local"]))
        try await control.apply(spec("cloud_models"), .map(["anthropic": "claude-opus-5"]))
        XCTAssertEqual(core.settingsFile.value.auxModels, ["fast": "local"])
        XCTAssertEqual(core.cloudModel(for: .anthropic), "claude-opus-5")
        try await control.apply(spec("cloud_models"), .map([:]))
        XCTAssertEqual(core.cloudModel(for: .anthropic), CloudProvider.anthropic.defaultModel)
    }

    func testAKeyThatConflictsOrIsUnknownIsRefusedByTheVoiceAndDictationSetters() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let control = RickSelfControl(core: core)
        do { try await control.apply(spec("voice_key"), .text("hyper")); XCTFail("an unknown key") } catch { XCTAssertTrue(error.localizedDescription.contains("is not a key")) }
        do { try await control.apply(spec("dictation.key"), .text("option")); XCTFail("the voice key") } catch { XCTAssertTrue(error is KeyConflict) }
        XCTAssertEqual(core.settingsFile.value.voiceKey, "option")
        try await control.apply(spec("dictation.key"), .text("fn"))
        XCTAssertEqual(core.settingsFile.value.dictation.key, "fn")
        try await control.apply(spec("voice_enabled"), .bool(false))
        XCTAssertFalse(core.settingsFile.value.voiceEnabled)
    }

    func testTextIsReadAsTheSpellingSettingsStores() throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let control = RickSelfControl(core: core)
        XCTAssertEqual(control.canonical(.chainEntry, "anthropic:claude-sonnet-5-5"), "anthropic:claude-sonnet-5-5")
        XCTAssertEqual(control.canonical(.chainEntry, "pcc"), "pcc")
        XCTAssertNil(control.canonical(.chainEntry, "gpt-9000"))
        XCTAssertEqual(control.canonical(.auxSlot, "vision"), "vision")
        XCTAssertNil(control.canonical(.auxSlot, "dreams"))
        XCTAssertEqual(control.canonical(.auxChoice, "same"), "same")
        XCTAssertEqual(control.canonical(.auxChoice, "openai:gpt-5"), "openai:gpt-5")
        XCTAssertNil(control.canonical(.auxChoice, "nowhere"))
        XCTAssertEqual(control.canonical(.effort, "high"), "high")
        XCTAssertNil(control.canonical(.effort, "extreme"))
        XCTAssertEqual(control.canonical(.provider, "openai"), "openai")
    }

    func testProvidersShowWhetherTheyAreSetUpAndNeverAKey() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let providers = await RickSelfControl(core: core).providers()
        XCTAssertEqual(Set(providers.map(\.name)), Set(CloudProvider.allCases.map(\.rawValue)))
        XCTAssertTrue(providers.allSatisfy { !$0.consented })
    }

    func testSourcesSwitchThroughTheSourcesSetterAndAreListedWithTheirState() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let control = RickSelfControl(core: core)
        let before = await control.connections().filter { $0.kind == .source }
        XCTAssertEqual(Set(before.map(\.name)), Set(PersonalSource.allCases.map(\.rawValue)))
        XCTAssertTrue(before.allSatisfy { !$0.enabled })
        try await control.setConnection(.source, "mail", enabled: true)
        XCTAssertTrue(core.settingsFile.value.sources.isOn(.mail))
        try await control.setConnection(.source, "mail", enabled: false)
        XCTAssertFalse(core.settingsFile.value.sources.isOn(.mail))
        do { try await control.setConnection(.source, "carrier-pigeon", enabled: true); XCTFail("an unknown source") } catch {}
    }

    func testSkillsAndAppCommandsAreListedAndSkillsSwitchLikeSettings() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        await core.refreshSkills()
        let control = RickSelfControl(core: core)
        let listed = await control.connections().filter { $0.kind == .skill }
        let skill = try XCTUnwrap(listed.first)
        XCTAssertTrue(skill.enabled)
        try await control.setConnection(.skill, skill.name, enabled: false)
        XCTAssertEqual(core.disabledSkills, [skill.name])
        let after = await control.connections().filter { $0.kind == .skill && $0.name == skill.name }
        XCTAssertEqual(after.map(\.enabled), [false])
        do { try await control.setConnection(.app, "no-slash", enabled: false); XCTFail("an app command needs a bundle id") } catch {}
    }

    func testOnlyAPersonsOwnTurnGetsTheSelfControlTools() async throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = DeferredBackend(contextSize: 100_000) { LocalBackend.apple }
        func names(_ source: TurnSource) async -> Set<String> {
            let kit = await core.turnKit(source: source, local: local, localSeesImages: false, model: ModelArgument("local"), messages: [.user("turn off the cursor companion")], turnContext: "", userWords: "turn off the cursor companion", taskID: nil)
            return Set(kit.tools.map(\.name))
        }
        let chat = await names(.notch)
        XCTAssertTrue(["settings", "models", "connections"].allSatisfy(chat.contains))
        XCTAssertFalse(chat.contains("meetings"), "no meetings store here")
        for source in [TurnSource.routine, .task] { let tools = await names(source); XCTAssertTrue(tools.isDisjoint(with: ["settings", "models", "connections", "meetings"]), "\(source)") }
    }
}
