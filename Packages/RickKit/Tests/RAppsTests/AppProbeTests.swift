import Foundation
import Testing
import RTools
@testable import RApps

@Test func channelsOfFakeApp() throws {
    let app = try FakeApp(); defer { app.remove() }
    let channels = AppProbe(searchDirs: []).channels(of: app.url)
    #expect(channels.scriptable && channels.urlSchemes == ["fakeapp"] && channels.canGenerate)
    #expect(Set(channels.bundledCLIs.map(\.lastPathComponent)) == ["fakectl", "bash"])
    #expect(AppProbe.resolveCLI("fakectl", bundle: app.url, searchDirs: [app.url.path + "/Contents/Resources/bin"]) != nil)
    #expect(AppProbe.resolveCLI("/bin/ls", bundle: app.url) == nil)
}

@Test func pathLinksIntoBundleAreFound() throws {
    let app = try FakeApp(); defer { app.remove() }
    let bin = app.url.deletingLastPathComponent().appendingPathComponent("pathbin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("fakectl"), withDestinationURL: app.url.appendingPathComponent("Contents/Resources/bin/fakectl"))
    try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("other"), withDestinationURL: URL(fileURLWithPath: "/bin/ls"))
    let probe = AppProbe(searchDirs: [bin.path])
    #expect(probe.channels(of: app.url).pathLinks == [bin.path + "/fakectl"])
    #expect(AppProbe.resolveCLI("fakectl", bundle: app.url, searchDirs: [bin.path]) != nil && AppProbe.resolveCLI("other", bundle: app.url, searchDirs: [bin.path]) == nil)
}

@Test func sdefParsesTypesAndTrimsToBudget() {
    let xml = """
    <dictionary><suite name="Standard Suite" description="std"><command name="open" code="aevtodoc"><direct-parameter type="file" description="x"/></command></suite>
    <suite name="Music Suite" description="music"><command name="play" code="x"><direct-parameter type="specifier" optional="yes"/><parameter name="once" type="boolean" optional="yes"/><result type="text"/></command>
    <command name="hidden" hidden="yes"><direct-parameter type="text"/></command>
    <class name="track" inherits="item"><property name="name" type="text" access="r"/><property name="rating" type="integer"/><element type="artwork"/><responds-to command="play"/></class>
    <enumeration name="state"><enumerator name="playing"/><enumerator name="paused"/></enumeration></suite></dictionary>
    """
    let suites = SdefParser.parse(xml)
    #expect(suites.map(\.name) == ["Standard Suite", "Music Suite"])
    let music = suites[1]
    #expect(music.commands.map(\.name) == ["play"] && music.commands[0].params == [.init(name: "once", type: "boolean", optional: true)] && music.commands[0].result == "text")
    #expect(music.classes[0].properties == [.init(name: "name", type: "text", writable: false), .init(name: "rating", type: "integer", writable: true)] && music.classes[0].responds == ["play"])
    let report = ProbeReport(bundleID: "x", appName: "x", appVersion: "", channels: AppProbe(searchDirs: []).channels(of: URL(fileURLWithPath: "/nonexistent")), suites: suites, clis: [])
    let full = report.dictionary()
    #expect(!full.truncated && full.text.range(of: "Music Suite")!.lowerBound < full.text.range(of: "Standard Suite")!.lowerBound)
    let tight = report.dictionary(budget: 120)
    #expect(tight.truncated && tight.text.count <= 120 && tight.text.hasPrefix("suite Music Suite"))
}

@Test func sdefIncludesAreMergedOnceSoMakeAndDeleteAreKnown() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sdef-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try """
    <dictionary xmlns:xi="http://www.w3.org/2003/XInclude"><suite name="Extra Suite"><class name="tag"/></suite>
    <xi:include href="Extra.sdef"/></dictionary>
    """.write(to: dir.appendingPathComponent("Extra.sdef"), atomically: true, encoding: .utf8)
    try "<dictionary><suite name=\"Verbs Suite\"><command name=\"tidy\"/><command name=\"save\"/></suite></dictionary>".write(to: dir.appendingPathComponent("Verbs.sdef"), atomically: true, encoding: .utf8)
    let xml = """
    <dictionary xmlns:xi="http://www.w3.org/2003/XInclude">
    <xi:include href="file://localhost/System/Library/ScriptingDefinitions/CocoaStandard.sdef" xpointer="xpointer(/dictionary/suite)"/>
    <xi:include href="Extra.sdef"/><xi:include href="https://example.com/remote.sdef"/><xi:include href="Missing.sdef"/>
    <xi:include href="Verbs.sdef" xpointer="xpointer(/dictionary/suite/node()[not(self::command and @name = 'save')])"/>
    <suite name="Notes Suite"><class name="note" plural="notes"><property name="name" type="text"/></class></suite></dictionary>
    """
    let suites = SdefParser.parse(xml, base: dir.appendingPathComponent("Fake.sdef"))
    #expect(suites.filter { $0.name == "Extra Suite" }.count == 1, "Extra.sdef includes itself; it is read once")
    #expect(suites.contains { $0.name == "Notes Suite" })
    #expect(suites.first { $0.name == "Verbs Suite" }?.commands.map(\.name) == ["tidy"], "a command the xpointer leaves out stays out")
    if FileManager.default.fileExists(atPath: "/System/Library/ScriptingDefinitions/CocoaStandard.sdef") {
        #expect(Set(suites.flatMap(\.commands).map(\.name)).isSuperset(of: ["make", "delete", "move", "duplicate", "count", "exists"]))
    }
    #expect(SdefParser.parse(xml).contains { $0.name == "Notes Suite" } && !SdefParser.parse(xml).contains { $0.name == "Extra Suite" }, "a relative include needs a base")
}

@Test func probesScriptableSystemApp() async throws {
    let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
    try #require(FileManager.default.fileExists(atPath: finder.path))
    let probe = AppProbe(searchDirs: [])
    #expect(probe.channels(of: finder).scriptable)
    let report = try await probe.probe(finder)
    #expect(report.bundleID == "com.apple.finder" && !report.suites.isEmpty)
    let text = report.dictionary()
    #expect(text.text.count <= AppProbe.dictionaryBudget && text.text.contains("cmd "))
}

@Test func probesBundledCLIWhenPresent() async throws {
    let docker = URL(fileURLWithPath: "/Applications/Docker.app")
    try #require(FileManager.default.fileExists(atPath: docker.appendingPathComponent("Contents/Resources/bin/docker").path), "Docker.app not installed")
    let report = try await AppProbe().probe(docker)
    let cli = try #require(report.clis.first { $0.path.hasSuffix("/bin/docker") })
    #expect(cli.help?.isEmpty == false)
}

@Test func helpRunsOnlyForCodeSignedByTheAppsTeamWithAScrubbedEnvironment() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let specs = Locked<[ProcessSpec]>([])
    let process = FakeProcess { spec in specs.withValue { $0.append(spec) }; return ProcessResult(output: "usage: fakectl") }
    var probe = AppProbe(process: process, searchDirs: [])
    probe.teamID = { _, _ in nil }
    #expect(try await probe.probe(app.url).clis.allSatisfy { $0.help == nil } && !specs.value.contains { $0.arguments == ["--help"] })
    probe.teamID = { url, _ in url.lastPathComponent == "fakectl" || url.pathExtension == "app" ? "TEAM1" : "OTHER" }
    let report = try await probe.probe(app.url)
    let helps = specs.value.filter { $0.arguments == ["--help"] }
    #expect(helps.map { URL(fileURLWithPath: $0.executable).lastPathComponent } == ["fakectl"] && report.clis.first { $0.path.hasSuffix("/fakectl") }?.help == "usage: fakectl")
    let spec = try #require(helps.first)
    #expect(spec.environment == ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "LANG": "C"] && spec.directory != nil && spec.directory?.path.hasPrefix(FileManager.default.temporaryDirectory.path) == true)
}

@Test func unsignedCodeHasNoTeamID() throws {
    let app = try FakeApp(); defer { app.remove() }
    #expect(AppProbe.teamID(of: app.url, validate: false) == nil && AppProbe.teamID(of: app.url.appendingPathComponent("Contents/Resources/bin/bash"), validate: true) == nil)
}

@Test func probesAreSharedForAWhile() {
    #expect(AppProbe.cached().links.count == AppProbe.cached().links.count)
    #expect(AppProbe.cached(ttl: 0).searchDirs == AppProbe.cached().searchDirs)
}
