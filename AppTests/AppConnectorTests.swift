@testable import Rick
import Foundation
import RApps
import XCTest

@MainActor
final class AppConnectorTests: XCTestCase {
    nonisolated(unsafe) private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("connector-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func fakeApp(_ id: String = "com.test.fake") throws -> URL {
        let app = root.appendingPathComponent("Fake.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try (["CFBundleIdentifier": id, "CFBundleName": "Fake"] as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"))
        return app
    }

    private func map(_ id: String = "com.test.fake", commands: [String] = ["list-things", "delete-thing"]) -> AppMap {
        AppMap(bundleID: id, appName: "Fake", summary: "Things.", groups: [CommandGroup(name: "things", commands: commands.map {
            AppCommand(name: $0, summary: "s", risk: .read, backend: .urlScheme(template: "fake:///\($0)"))
        })])
    }

    private func connector(issues: [String] = [], delay: Duration = .zero, calls: Counter = Counter(), fail: Bool = false, result: AppMap? = nil) -> AppConnector {
        let made = result ?? map()
        return AppConnector(store: AppMapStore(directory: root.appendingPathComponent("apps"))) { _, progress in
            calls.count += 1
            progress(.designing)
            try await Task.sleep(for: delay)
            if fail { throw AppsError.noValidCommands(["nothing usable"]) }
            progress(.checking)
            return AppMapValidation(map: made, issues: issues)
        }
    }

    final class Counter: @unchecked Sendable { var count = 0 }

    func testConnectInstallsTheMapAndReportsDone() async throws {
        let app = try fakeApp(), connector = connector(issues: ["dropped x"])
        let made = try await connector.connect(at: app)
        XCTAssertEqual(made.commands.count, 2)
        XCTAssertEqual(connector.maps.map(\.bundleID), ["com.test.fake"])
        XCTAssertEqual(connector.phases["com.test.fake"], .done(commands: 2, issues: ["dropped x"]))
    }

    func testAnAppIsNeverDoneBeforeItsMapIsListed() async throws {
        let app = try fakeApp(), connector = connector()
        let connecting = Task { try await connector.connect(at: app) }
        while connector.phases["com.test.fake"]?.isRunning != false {
            await Task.yield()
        }
        XCTAssertFalse(connector.maps.isEmpty, "a done app with no map shows Create CLI again")
        _ = try await connecting.value
    }

    func testFailureLeavesNoMapAndShowsTheProblem() async throws {
        let app = try fakeApp(), connector = connector(fail: true)
        do { _ = try await connector.connect(at: app); XCTFail("should throw") } catch {}
        XCTAssertTrue(connector.maps.isEmpty)
        guard case .failed(let problem) = connector.phases["com.test.fake"] else { return XCTFail("not failed") }
        XCTAssertTrue(problem.contains("nothing usable"))
    }

    func testTwoCallsForOneAppShareOneGeneration() async throws {
        let app = try fakeApp(), calls = Counter(), connector = connector(delay: .milliseconds(100), calls: calls)
        async let first = connector.connect(at: app)
        async let second = connector.connect(at: app)
        _ = try await (first, second)
        XCTAssertEqual(calls.count, 1)
    }

    func testCancelStopsTheGenerationAndInstallsNothing() async throws {
        let app = try fakeApp(), connector = connector(delay: .seconds(30))
        let task = Task { try await connector.connect(at: app) }
        try await Task.sleep(for: .milliseconds(50))
        connector.cancel(bundleID: "com.test.fake")
        do { _ = try await task.value; XCTFail("should cancel") } catch {}
        XCTAssertTrue(connector.maps.isEmpty)
        XCTAssertNil(connector.phases["com.test.fake"])
    }

    func testAJoinedCallSeesOrdinaryFailureWhenThePaneCancels() async throws {
        let app = try fakeApp(), connector = connector(delay: .seconds(30))
        let owner = Task { try await connector.connect(at: app) }
        try await Task.sleep(for: .milliseconds(50))
        let joiner = Task { try await connector.connect(at: app) }
        try await Task.sleep(for: .milliseconds(50))
        connector.cancel(bundleID: "com.test.fake")
        do { _ = try await joiner.value; XCTFail("should fail") } catch { XCTAssertFalse(error is CancellationError) }
        _ = try? await owner.value
    }

    func testDisconnectDuringAGenerationLeavesNothingInstalled() async throws {
        let app = try fakeApp(), connector = connector(delay: .milliseconds(200))
        let task = Task { try await connector.connect(at: app) }
        try await Task.sleep(for: .milliseconds(50))
        try await connector.disconnect(bundleID: "com.test.fake")
        _ = try? await task.value
        await connector.reload()
        XCTAssertTrue(connector.maps.isEmpty)
    }

    func testRegenerateKeepsTurnedOffCommandsOffAndDisconnectRemoves() async throws {
        let app = try fakeApp(), connector = connector()
        _ = try await connector.connect(at: app)
        try await connector.setCommand("delete-thing", enabled: false, bundleID: "com.test.fake")
        _ = try await connector.connect(at: app)
        XCTAssertEqual(connector.maps.first?.command(named: "delete-thing")?.enabled, false)
        XCTAssertEqual(connector.maps.first?.command(named: "list-things")?.enabled, true)
        try await connector.disconnect(bundleID: "com.test.fake")
        XCTAssertTrue(connector.maps.isEmpty)
        XCTAssertNil(connector.phases["com.test.fake"])
    }

    func testAnAppWithoutABundleIDIsRefused() async {
        do { _ = try await connector().connect(at: root); XCTFail("should throw") } catch { XCTAssertEqual(error as? AppsError, .notInstalled(root.path)) }
    }

    func testListingSplitsConnectedFromAvailableAndRanksBuildableFirst() {
        let apps = ["Alpha", "Bravo", "Charlie", "Delta"].map { MacApp(id: "id.\($0)", name: $0, path: "/Applications/\($0).app") }
        let scriptable = AppChannels(scriptable: true, urlSchemes: [], bundledCLIs: [], pathLinks: [])
        let none = AppChannels(scriptable: false, urlSchemes: [], bundledCLIs: [], pathLinks: [])
        let channels = ["id.Alpha": none, "id.Charlie": scriptable]
        let listing = AppsListing(apps: apps, maps: [map("id.Delta")], channels: channels, query: "")
        XCTAssertEqual(listing.connected.map(\.bundleID), ["id.Delta"])
        XCTAssertEqual(listing.available.map(\.name), ["Charlie", "Bravo", "Alpha"], "buildable, then not yet looked at, then no channel")
        XCTAssertEqual(AppsListing(apps: apps, maps: [], channels: channels, query: "br").available.map(\.name), ["Bravo"])
        XCTAssertEqual(AppsListing(apps: apps, maps: [map("id.Delta")], channels: channels, query: "id.delta").connected.count, 1)
        XCTAssertTrue(AppsListing(apps: [], maps: [], channels: [:], query: "x").available.isEmpty)
    }

    func testChannelCaptionNamesTheWaysIn() {
        let all = AppChannels(scriptable: true, urlSchemes: ["x"], bundledCLIs: [URL(fileURLWithPath: "/a")], pathLinks: [])
        XCTAssertEqual(all.caption.components(separatedBy: ",").count, 3)
        XCTAssertEqual(AppChannels(scriptable: false, urlSchemes: [], bundledCLIs: [], pathLinks: []).caption, "")
    }

    func testThePerAppChoiceHelpersAreGone() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App/Views/Connections/AppsPane.swift"), encoding: .utf8)
        for gone in ["appControlKey", "AppControlChoice", "AppsFilter"] { XCTAssertFalse(source.contains(gone), gone) }
    }
}
