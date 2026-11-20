import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RComputer
import RMCP

private let excluded: Set<String> = [
    "kill_app", "install_extension", "parse_visual_regions", "install_ffmpeg", "replay_trajectory", "get_accessibility_tree",
    "check_for_update", "set_config", "start_recording", "stop_recording", "run_script",
]

// MARK: Catalog and names

@Test func theSnapshotHoldsEveryExposedToolAndNothingExcluded() {
    let catalog = CuaToolCatalog.bundled
    let names = Set(catalog.entries.map(\.name))
    #expect(names == CuaToolNames.all)
    #expect(names.isDisjoint(with: excluded))
    #expect(!catalog.driverVersion.isEmpty && !catalog.instructions.isEmpty)
    #expect(catalog.entries.map(\.name) == catalog.entries.map(\.name).sorted(), "a stable order keeps the cached prompt prefix the same bytes")
}

@Test func theNameSetsAgreeWithEachOther() {
    #expect(CuaToolNames.observation.isDisjoint(with: CuaToolNames.acting))
    #expect(CuaToolNames.core.isSubset(of: CuaToolNames.all) && CuaToolNames.workerAllowed.isSubset(of: CuaToolNames.all))
    #expect(CuaToolNames.observation.isSubset(of: CuaToolNames.workerAllowed))
    #expect(CuaToolNames.core.isDisjoint(with: CuaToolNames.observation.subtracting(["list_apps", "list_windows", "get_window_state"])))
}

// MARK: Schemas

@Test func everyToolBuildsASchemaWithoutASessionField() throws {
    let tools = try CuaToolCatalog.bundled.tools(session: "rick-t")
    #expect(tools.count == CuaToolNames.all.count)
    for tool in tools {
        let json = String(decoding: try JSONEncoder().encode(tool.parameters), as: UTF8.self)
        #expect(!json.contains("\"session\""), "\(tool.name) shows the model a session field")
        #expect(!tool.description.isEmpty)
    }
}

@Test func aRequiredSessionIsDroppedFromTheModelSchema() throws {
    let download = try #require(try CuaToolCatalog.bundled.tools(named: ["browser_download"], session: "s").first)
    let json = String(decoding: try JSONEncoder().encode(download.parameters), as: UTF8.self)
    #expect(json.contains("destination_root") && !json.contains("session"))
}

@Test func runStepsKeepsItsStepsAndTheToolsAStepCanName() throws {
    let steps = try #require(try CuaToolCatalog.bundled.tools(named: ["run_steps"], session: "s").first)
    let json = String(decoding: try JSONEncoder().encode(steps.parameters), as: UTF8.self)
    #expect(json.contains("steps") && json.contains("double_click") && json.contains("wait_for") && json.contains("observe"))
}

// MARK: Read-only

@Test func runStepsReadsOnlyWhenEveryStepDoes() throws {
    let tools = try CuaToolCatalog.bundled.tools(named: ["run_steps", "list_apps", "click"], session: "s")
    let steps = try #require(tools.first { $0.name == "run_steps" })
    func reads(_ json: String) throws -> Bool { steps.isReadOnly(try GeneratedContent(json: json)) }
    #expect(try reads(#"{"steps":[{"wait_for":{"text":"Done"}}]}"#))
    #expect(try reads(#"{"steps":[{"tool":"zoom","args":{}},{"expect":[{"text":"x"}]}]}"#))
    #expect(try !reads(#"{"steps":[{"tool":"click","args":{"x":1,"y":2}}]}"#))
    #expect(try !reads(#"{"steps":[{"wait_for":{"text":"Done"}},{"type_text":{"text":"hi"}}]}"#))
    #expect(try !reads(#"{"steps":[]}"#))
    #expect(try tools.first { $0.name == "list_apps" }.map { $0.isReadOnly(try GeneratedContent(json: "{}")) } == true)
    #expect(try tools.first { $0.name == "click" }.map { $0.isReadOnly(try GeneratedContent(json: "{}")) } == false)
}

// MARK: Rendering

@Test func aDriverResultBecomesAVerdictLineTextAndPictures() throws {
    let result = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
    {"content":[{"type":"text","text":"clicked"},{"type":"image","data":"QUJD","mimeType":"image/jpeg"},{"type":"text","text":"second"}],
     "structuredContent":{"effect":"confirmed","summary":"Pressed Save"}}
    """#.utf8))
    let picture = CuaRender.picture(result)
    #expect(picture.text == #"{"effect":"confirmed","summary":"Pressed Save"}"# + "\nclicked\nsecond")
    #expect(picture.images.map(\.mediaType) == ["image/jpeg"] && picture.images.first?.base64Data == "QUJD")
}

@Test func aFailureAndAnOsPromptCarryTheCodesTheLoopReads() throws {
    func verdict(_ json: String) throws -> JSONValue {
        let text = CuaRender.picture(try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))).text
        return try JSONDecoder().decode(JSONValue.self, from: Data(text.split(separator: "\n").first!.utf8))
    }
    let failed = try verdict(#"{"content":[{"type":"text","text":"no"}],"isError":true,"structuredContent":{"code":"window_id_not_found","hint":"list windows"}}"#)
    #expect(failed["effect"]?.string == "failed" && failed["error_code"]?.string == "window_id_not_found")
    let prompt = try verdict(#"{"content":[],"isError":true,"structuredContent":{"status":"refused","refusal":{"code":"security_prompt_protected"}}}"#)
    #expect(prompt["effect"]?.string == "refused" && prompt["error_code"]?.string == "system_prompt")
    #expect(try verdict(#"{"content":[{"type":"text","text":"apps"}]}"#)["effect"]?.string == "read")
    #expect(try verdict(#"{"content":[],"structuredContent":{"status":"unknown"}}"#)["effect"]?.string == "unknown")
}

// MARK: Through a driver

private let fakeDriver = #"""
#!/usr/bin/python3 -u
import json, sys, time
if sys.argv[1] == "serve":
    open(sys.argv[sys.argv.index("--socket") + 1], "w").close()
    time.sleep(600)
for line in sys.stdin:
    message = json.loads(line)
    if "id" not in message:
        continue
    if message["method"] == "initialize":
        result = {"protocolVersion": "2025-06-18", "capabilities": {}, "instructions": "fake driver", "serverInfo": {"name": "fake", "version": "1"}}
    else:
        arguments = json.dumps(message["params"]["arguments"], sort_keys=True, separators=(",", ":"))
        result = {"content": [{"type": "text", "text": message["params"]["name"] + " " + arguments}, {"type": "image", "data": "QUJD", "mimeType": "image/png"}],
                  "structuredContent": {"effect": "confirmed"}}
    print(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}), flush=True)
"""#

private func withFakeDriver(_ body: (CuaDriverHost) async throws -> Void) async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("fake-cua-\(UUID().uuidString)")
    try Data(fakeDriver.utf8).write(to: path)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
    setenv("RICK_CUA_DRIVER_PATH", path.path, 1)
    let host = CuaDriverHost()
    defer { unsetenv("RICK_CUA_DRIVER_PATH"); try? FileManager.default.removeItem(at: path) }
    do { try await body(host) } catch { await host.killNow(); throw error }
    await host.killNow()
}

@Suite(.serialized) struct CuaDriverHostTests {
    @Test func aToolCallCarriesTheOwnersSessionAndReturnsTheDriversPictures() async throws {
        try await withFakeDriver { host in
            let seen = SeenCalls()
            let click = try #require(try CuaToolCatalog.bundled.tools(named: ["click"], session: "rick-7", host: host, gate: { name, arguments in await seen.add(name, arguments) }).first)
            let result = try await click.call(arguments: GeneratedContent(json: #"{"x":3,"y":4,"session":"model-made-this-up"}"#))
            #expect(result.text.contains(#"click {"session":"rick-7","x":3,"y":4}"#), Comment(rawValue: result.text))
            #expect(result.images.count == 1 && result.text.hasPrefix(#"{"effect":"confirmed"}"#))
            let calls = await seen.calls
            #expect(calls.count == 1 && calls[0].0 == "click" && calls[0].1["session"] == nil && calls[0].1["x"] == .number(3))
        }
    }

    @Test func aRefusingGateKeepsTheCallFromTheDriver() async throws {
        try await withFakeDriver { host in
            struct Refused: Error {}
            let click = try #require(try CuaToolCatalog.bundled.tools(named: ["click"], session: "s", host: host, gate: { _, _ in throw Refused() }).first)
            await #expect(throws: Refused.self) { try await click.call(arguments: GeneratedContent(json: #"{"x":1,"y":1}"#)) }
        }
    }

    @Test func theDriverComesBackAfterACancelAndAKill() async throws {
        try await withFakeDriver { host in
            let apps = try #require(try CuaToolCatalog.bundled.tools(named: ["list_apps"], session: "s", host: host).first)
            func listed() async throws -> Bool { try await apps.call(arguments: GeneratedContent(json: "{}")).text.contains("list_apps") }
            #expect(try await listed())
            await host.cancelInFlight()
            #expect(try await listed())
            await host.killNow()
            #expect(try await listed())
            await host.restart()
            #expect(try await listed())
        }
    }

    @Test func callsQueueBehindEachOther() async throws {
        try await withFakeDriver { host in
            let apps = try #require(try CuaToolCatalog.bundled.tools(named: ["list_apps"], session: "s", host: host).first)
            let results = try await withThrowingTaskGroup(of: Bool.self) { group in
                for _ in 0..<5 { group.addTask { try await apps.call(arguments: GeneratedContent(json: "{}")).text.contains("list_apps") } }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(results == Array(repeating: true, count: 5))
        }
    }

    @Test func aMissingBinaryIsATypedError() async {
        setenv("RICK_CUA_DRIVER_PATH", "/nonexistent/cua-driver", 1)
        defer { unsetenv("RICK_CUA_DRIVER_PATH") }
        let host = CuaDriverHost()
        await #expect(throws: ChatError.self) { try await host.call(name: "list_apps", arguments: .object([:])) }
    }
}

private actor SeenCalls {
    private(set) var calls: [(String, JSONValue)] = []
    func add(_ name: String, _ arguments: JSONValue) { calls.append((name, arguments)) }
}
