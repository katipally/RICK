@testable import Rick
import Foundation
import RChat
import RHome
import RStore
import RTools
import XCTest

@MainActor
final class SettingsPanesTests: XCTestCase {
    private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("rick-panes-\(UUID().uuidString)") }

    func testMemoryListsForgetsAndUndoesAndHandlesNone() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryStore(directory: root)
        let model = MemoryPaneModel(store: store)
        await model.load()
        XCTAssertTrue(model.loaded && model.facts.isEmpty)
        let fact = try await store.remember("The user prefers short answers.", source: "keep it short")
        await model.load()
        XCTAssertEqual(model.facts.map(\.text), ["The user prefers short answers."])
        await model.forget(fact)
        XCTAssertTrue(model.facts.isEmpty && model.undoable?.text == fact.text)
        await model.undo()
        XCTAssertEqual(model.facts.map(\.text), [fact.text])
        XCTAssertNil(model.undoable)
    }

    func testExportListsEveryMemoryWithItsSourceUnderItsItem() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryStore(directory: root)
        _ = try await store.remember("Prefers short answers", source: "keep it short")
        _ = try await store.remember("Works with Alex Chen", source: "I work with Alex Chen")
        let text = MemoryPaneModel.exported(await store.facts())
        XCTAssertTrue(text.hasPrefix("# What Rick remembers\n\n- "))
        XCTAssertTrue(text.contains("- Prefers short answers\n  Saved 20") && text.contains(". You said: keep it short\n"))
        XCTAssertTrue(text.contains("- Works with Alex Chen\n  Saved 20") && text.contains(". You said: I work with Alex Chen\n"))
        XCTAssertEqual(MemoryPaneModel.exported([]), "# What Rick remembers\n\nNothing yet.\n")
    }

    func testMemoryWithoutAStoreIsEmptyAndANeverLoadedPaneIsNotLoaded() async {
        let model = MemoryPaneModel(store: nil)
        XCTAssertFalse(model.loaded)
        await model.load()
        XCTAssertTrue(model.loaded && model.facts.isEmpty)
    }

    func testAHugeMemoryListShowsAPageAndSaysHowManyAreHidden() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryStore(directory: root)
        for number in 0..<130 { _ = try await store.remember("Fact number \(number) about cats", source: "number \(number)") }
        let facts = await store.facts()
        let all = MemoryPaneModel.visible(facts, matching: "")
        XCTAssertEqual(all.shown.count, MemoryPaneModel.rowLimit)
        XCTAssertEqual(all.hidden, 30)
        let some = MemoryPaneModel.visible(facts, matching: "  NUMBER 24 ")
        XCTAssertEqual(some.shown.count, 1)
        XCTAssertEqual(some.hidden, 0)
        XCTAssertEqual(MemoryPaneModel.visible(facts, matching: "zebra").shown.count, 0)
    }

    func testAppsAreFilteredByNameOrBundleAndCapped() {
        var apps = (0..<5_000).map { InstalledApp(name: "App \($0)", bundleID: "com.example.app\($0)", path: "/Applications/App \($0).app") }
        apps.append(InstalledApp(name: "Mail", bundleID: "com.apple.mail", path: "/System/Applications/Mail.app"))
        let all = ConnectionsModel.visible(apps, matching: "")
        XCTAssertEqual(all.shown.count, ConnectionsModel.appLimit)
        XCTAssertEqual(all.hidden, 5_001 - ConnectionsModel.appLimit)
        XCTAssertEqual(ConnectionsModel.visible(apps, matching: "apple.mail").shown.map(\.name), ["Mail"])
        XCTAssertTrue(ConnectionsModel.visible([], matching: "x").shown.isEmpty)
    }

    func testUnknownIsNeverShownAsReady() {
        XCTAssertEqual(ProbeFinding.State.unknown.label(in: .access), "Unknown")
        XCTAssertEqual(ProbeFinding.State.unknown.label(in: .commands), "Unknown")
        XCTAssertEqual(ProbeFinding.State.unknown.label(in: .apps), "Unknown")
        XCTAssertTrue(ProbeSnapshot.findings(nil).allSatisfy { $0.state.label(in: $0.group) == "Unknown" })
    }

    func testBrowserConsentDefaultsToTheFirstBrowserAndChangesPerBrowser() async throws {
        let root = folder()
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        let installed = ["Google Chrome", "Brave Browser"]
        XCTAssertEqual(core.consentedBrowsers(installed: installed), ["Google Chrome"])
        XCTAssertEqual(core.consentedBrowsers(installed: []), [])
        try await core.setBrowserConsent("Brave Browser", granted: true, installed: installed)
        XCTAssertEqual(core.consentedBrowsers(installed: installed), ["Google Chrome", "Brave Browser"])
        try await core.setBrowserConsent("Google Chrome", granted: false, installed: installed)
        XCTAssertEqual(core.consentedBrowsers(installed: installed), ["Brave Browser"])
        try await core.setBrowserConsent("Brave Browser", granted: false, installed: installed)
        XCTAssertEqual(core.consentedBrowsers(installed: installed), [])
    }
}

/// XCTest hosts the real app, so its launch must start nothing that reads the person's Keychain, files, socket, network or permissions.
@MainActor
final class StartupGateTests: XCTestCase {
    func testTheHostedAppStartsNoServices() async throws {
        XCTAssertTrue(TestRun.isActive)
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(AppDelegate.startedServices)
    }
}
