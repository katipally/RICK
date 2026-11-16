import Foundation
import Testing
import os
@testable import RApps

private final class Scans: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (count: 0, apps: [MacApp]()))
    var count: Int { state.withLock { $0.count } }
    func install(_ name: String) { state.withLock { $0.apps.append(MacApp(id: "test.\(name)", name: name, path: "/Applications/\(name).app")) } }
    func scan() -> [MacApp] { state.withLock { $0.count += 1; return $0.apps } }
}

@Test func theListIsScannedOnceAndKeptUntilSomethingChanges() async {
    let scans = Scans()
    scans.install("Notes")
    let cache = InstalledAppsCache(scan: { scans.scan() })
    #expect(await cache.apps().map(\.name) == ["Notes"])
    _ = await cache.apps()
    _ = await cache.apps()
    #expect(scans.count == 1)
    scans.install("Linear")
    #expect(await cache.apps().map(\.name) == ["Notes"], "nothing said the folders changed")
    cache.invalidate()
    #expect(await cache.apps().map(\.name) == ["Notes", "Linear"], "an app installed after the first scan appears once the folders are reported changed")
}

@Test func callersThatArriveTogetherShareOneScan() async {
    let scans = Scans()
    let cache = InstalledAppsCache(scan: { Thread.sleep(forTimeInterval: 0.1); return scans.scan() })
    await withTaskGroup(of: Int.self) { group in
        for _ in 0..<8 { group.addTask { await cache.apps().count } }
        for await _ in group {}
    }
    #expect(scans.count == 1)
}

@Test func aChangeWhileAScanRunsIsNotLost() async {
    let scans = Scans()
    let cache = InstalledAppsCache(scan: {
        let seen = scans.scan()
        Thread.sleep(forTimeInterval: 0.2)
        return seen
    })
    async let first = cache.apps()
    try? await Task.sleep(for: .milliseconds(50))
    scans.install("Late")
    cache.invalidate()
    _ = await first
    #expect(await cache.apps().map(\.name) == ["Late"], "the scan that began before the change does not stand in for the one after it")
}

@Test func aListPastItsAgeIsReturnedAtOnceAndReplacedInTheBackground() async throws {
    let scans = Scans()
    scans.install("Notes")
    let cache = InstalledAppsCache(refreshAfter: 0.05, scan: { scans.scan() })
    _ = await cache.apps()
    try await Task.sleep(for: .milliseconds(100))
    scans.install("Linear")
    #expect(await cache.apps().map(\.name) == ["Notes"], "no turn waits for a refresh")
    try await Task.sleep(for: .milliseconds(300))
    #expect(await cache.apps().map(\.name) == ["Notes", "Linear"])
}

@Test func anAppCopiedIntoAWatchedFolderAppearsWithoutAnyoneAskingToScan() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("apps-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = InstalledAppsCache(scan: { MacApp.scan(roots: [root.path]) })
    cache.watch(roots: [root.path])
    #expect(await cache.apps().isEmpty)
    let contents = root.appendingPathComponent("Fresh.app/Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.fresh"], format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
    var found = false
    for _ in 0..<100 where !found {
        found = await cache.apps().map(\.id) == ["test.fresh"]
        if !found { try await Task.sleep(for: .milliseconds(100)) }
    }
    #expect(found, "the folder watch reported the new app within ten seconds")
}
