import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RComputer
import RMCP
import os

private let excluded: Set<String> = [
    "kill_app", "install_extension", "parse_visual_regions", "install_ffmpeg", "replay_trajectory", "get_accessibility_tree",
    "check_for_update", "set_config", "start_recording", "stop_recording", "run_script", "get_recording_state",
    "browser_prepare", "browser_navigate", "browser_motion_policy", "browser_click", "browser_type", "browser_select", "browser_dialog", "browser_set_input_files", "browser_download", "browser_pointer",
    "page", "get_browser_state", "get_guide", "get_config", "health_report", "check_permissions", "clipboard_read", "clipboard_write",
]

/// The snapshot keeps these, which the host calls itself, so the model is never offered them.
private let hostOwned: Set<String> = [
    "start_session", "end_session", "list_sessions", "get_session", "get_agent_cursor_state", "set_agent_cursor_enabled", "set_agent_cursor_motion", "set_agent_cursor_theme",
]

// MARK: Catalog and names

@Test func theSnapshotHoldsEveryExposedToolAndNothingExcluded() {
    let catalog = DriverToolCatalog.bundled
    let names = Set(catalog.entries.map(\.name))
    #expect(names.subtracting(hostOwned) == DriverToolNames.all.subtracting(["replay_demo"]) && DriverToolNames.all.isDisjoint(with: hostOwned))
    #expect(names.isDisjoint(with: excluded))
    #expect(!catalog.driverVersion.isEmpty && !catalog.instructions.isEmpty)
    #expect(catalog.entries.map(\.name) == catalog.entries.map(\.name).sorted(), "a stable order keeps the cached prompt prefix the same bytes")
}

@Test func theNameSetsAgreeWithEachOther() {
    #expect(DriverToolNames.observation.isDisjoint(with: DriverToolNames.acting))
    #expect(DriverToolNames.core.isSubset(of: DriverToolNames.all))
    #expect(DriverToolNames.core.isDisjoint(with: DriverToolNames.observation.subtracting(["list_apps", "list_windows", "get_window_state"])))
}

// MARK: Schemas

@Test func everyToolBuildsASchemaWithoutASessionField() throws {
    let tools = try DriverToolCatalog.bundled.tools(session: "rick-t")
    #expect(Set(tools.map(\.name)) == DriverToolNames.all.subtracting(["replay_demo"]))
    for tool in tools {
        let json = String(decoding: try JSONEncoder().encode(tool.parameters), as: UTF8.self)
        #expect(!json.contains("\"session\""), "\(tool.name) shows the model a session field")
        #expect(!tool.description.isEmpty)
    }
}

@Test func aRequiredSessionIsDroppedFromTheModelSchema() throws {
    let cursor = try #require(try DriverToolCatalog.bundled.tools(named: ["set_agent_cursor_enabled"], session: "s").first)
    let json = String(decoding: try JSONEncoder().encode(cursor.parameters), as: UTF8.self)
    #expect(json.contains("\"enabled\"") && !json.contains("\"session\""))
}

@Test func runStepsKeepsItsStepsAndTheToolsAStepCanName() throws {
    let steps = try #require(try DriverToolCatalog.bundled.tools(named: ["run_steps"], session: "s").first)
    let json = String(decoding: try JSONEncoder().encode(steps.parameters), as: UTF8.self)
    #expect(json.contains("steps") && json.contains("double_click") && json.contains("wait_for") && json.contains("observe"))
}

// MARK: Read-only

@Test func runStepsReadsOnlyWhenEveryStepDoes() throws {
    let tools = try DriverToolCatalog.bundled.tools(named: ["run_steps", "list_apps", "click"], session: "s")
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
    let picture = DriverRender.picture(result)
    #expect(picture.text == #"{"effect":"confirmed","summary":"Pressed Save"}"# + "\nclicked\nsecond")
    #expect(picture.images.map(\.mediaType) == ["image/jpeg"] && picture.images.first?.base64Data == "QUJD")
}

@Test func aWindowReadSaysItsSizeIsTheScreenshotAndGivesTheWindowFrameInPoints() throws {
    let result = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
    {"content":[{"type":"text","text":"window_id=7 pid=9 size=1280x800 elements=4 snapshot_id=s1\n\n- [0] AXButton"}],
     "structuredContent":{"window_bounds":{"x":0,"y":38,"width":640,"height":400},"degraded_reason":"ax_tree_empty: the walk found nothing"}}
    """#.utf8))
    let text = DriverRender.picture(result).text
    #expect(text.contains("window_id=7 pid=9 screenshot=1280x800px (not the window size) window_frame=0,38 640x400 points elements=4"))
    #expect(text.hasSuffix("\ndegraded: ax_tree_empty: the walk found nothing") && !text.contains(" size="))
}

private func verdict(_ json: String) throws -> JSONValue {
    let text = DriverRender.picture(try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))).text
    return try JSONDecoder().decode(JSONValue.self, from: Data(text.split(separator: "\n").first!.utf8))
}

@Test func aFailureAndAnOsPromptCarryTheCodesTheLoopReads() throws {
    let failed = try verdict(#"{"content":[{"type":"text","text":"no"}],"isError":true,"structuredContent":{"code":"window_id_not_found","hint":"list windows"}}"#)
    #expect(failed["effect"]?.string == "failed" && failed["error_code"]?.string == "window_id_not_found")
    let prompt = try verdict(#"{"content":[],"isError":true,"structuredContent":{"status":"refused","refusal":{"code":"security_prompt_protected"}}}"#)
    #expect(prompt["effect"]?.string == "refused" && prompt["error_code"]?.string == "system_prompt")
    #expect(try verdict(#"{"content":[{"type":"text","text":"apps"}]}"#)["effect"]?.string == "read")
    #expect(try verdict(#"{"content":[],"structuredContent":{"status":"unknown"}}"#)["effect"]?.string == "unknown")
}

@Test func theDriversNewCodesReachTheVerdictLine() throws {
    for code in ["window_on_other_space", "window_frame_not_settable", "target_not_frontmost"] {
        let refused = try verdict(#"{"content":[{"type":"text","text":"no"}],"isError":true,"structuredContent":{"code":"\#(code)","effect":"refused"}}"#)
        #expect(refused["effect"]?.string == "refused" && refused["error_code"]?.string == code && refused["note"] == nil, "\(code)")
    }
    let drag = try verdict(#"{"content":[{"type":"text","text":"no"}],"isError":true,"structuredContent":{"code":"background_drag_unsupported","effect":"no_drop"}}"#)
    #expect(drag["effect"]?.string == "no_drop" && drag["error_code"]?.string == "background_drag_unsupported")
    for code in ["min_size_enforced", "max_size_enforced"] {
        let held = try verdict(#"{"content":[{"type":"text","text":"\#(code): the app limits this window's size"}],"structuredContent":{"effect":"confirmed"}}"#)
        #expect(held["effect"]?.string == "confirmed" && held["note"]?.string == code && held["error_code"] == nil, "\(code)")
        let coded = try verdict(#"{"content":[],"structuredContent":{"effect":"confirmed","code":"\#(code)"}}"#)
        #expect(coded["note"]?.string == code && coded["error_code"] == nil, "\(code)")
    }
    let electron = try verdict(#"{"content":[],"structuredContent":{"effect":"unverifiable","unverifiable_reason":"electron_web_content_not_diffable"}}"#)
    #expect(electron["effect"]?.string == "unverifiable" && electron["note"]?.string == "electron_web_content_not_diffable")
    let opened = try verdict(#"{"content":[],"structuredContent":{"effect":"confirmed","ax_error":-25204}}"#)
    #expect(opened["effect"]?.string == "confirmed" && opened["note"]?.string == "ax_error -25204")
    #expect(try verdict(#"{"content":[],"structuredContent":{"effect":"failed","ax_error":-25204}}"#)["note"] == nil)
}

// MARK: Through a driver

struct DriverHostTests {
    @Test func aToolCallCarriesTheOwnersSessionAndReturnsTheDriversPictures() async throws {
        try await withFakeDriver { host in
            let seen = SeenCalls()
            let click = try #require(try DriverToolCatalog.bundled.tools(named: ["click"], session: "rick-7", host: host, gate: { name, arguments in await seen.add(name, arguments); return arguments }).first)
            let result = try await click.call(arguments: GeneratedContent(json: #"{"x":3,"y":4,"session":"model-made-this-up"}"#))
            #expect(result.text.contains(#"click {"session":"rick-7","x":3,"y":4}"#), Comment(rawValue: result.text))
            #expect(result.images.count == 1 && result.text.hasPrefix(#"{"effect":"confirmed"}"#))
            let calls = await seen.calls
            #expect(calls.count == 1 && calls[0].0 == "click" && calls[0].1["session"] == nil && calls[0].1["x"] == .number(3))
        }
    }

    @Test func aLaunchNamesTheWindowItFoundBeforeTheModelReadsTheApp() async throws {
        let reply = #"{"content":[{"type":"text","text":"Launched"}],"structuredContent":{"effect":"confirmed","pid":41,"windows":[{"window_id":5,"layer":0,"is_on_screen":true}]}}"#
        try await withFakeDriver(reply: reply) { host in
            let launch = try #require(try DriverToolCatalog.bundled.tools(named: ["launch_app"], session: "s", host: host).first)
            let result = try await launch.call(arguments: GeneratedContent(json: #"{"name":"Excel"}"#))
            #expect(result.text.hasSuffix("Launched\nready window_id 5"), Comment(rawValue: result.text))
        }
    }

    @Test func aRefusingGateKeepsTheCallFromTheDriver() async throws {
        try await withFakeDriver { host in
            struct Refused: Error {}
            let click = try #require(try DriverToolCatalog.bundled.tools(named: ["click"], session: "s", host: host, gate: { _, _ in throw Refused() }).first)
            await #expect(throws: Refused.self) { try await click.call(arguments: GeneratedContent(json: #"{"x":1,"y":1}"#)) }
        }
    }

    @Test func aCallIsAStepFromItsStartWhetherItRunsFailsOrIsRefused() async throws {
        func record(_ trace: ToolTrace) -> OSAllocatedUnfairLock<[ToolStepEvent]> {
            let events = OSAllocatedUnfairLock(initialState: [ToolStepEvent]())
            _ = trace.subscribe { event in events.withLock { $0.append(event) } }
            return events
        }
        let words: DriverDescribe = { tool, _ in "Clicking Save in Notes" + (tool == "click" ? "" : "?") }
        let ran = ToolTrace(), refused = ToolTrace(), failed = ToolTrace()
        let (ranEvents, refusedEvents, failedEvents) = (record(ran), record(refused), record(failed))
        try await withFakeDriver { host in
            let click = try #require(try DriverToolCatalog.bundled.tools(named: ["click"], session: "s", host: host, trace: ran, describe: words).first)
            _ = try await click.call(arguments: GeneratedContent(json: #"{"x":1,"y":1}"#))
            let refusing = try #require(try DriverToolCatalog.bundled.tools(named: ["click"], session: "s", host: host, gate: { _, _ in throw DriverRefusal(code: "missing_target_pid", message: "No input was sent") }, trace: refused, describe: words).first)
            _ = try await refusing.call(arguments: GeneratedContent(json: #"{"x":1,"y":1}"#))
        }
        try await withFakeDriver(reply: #"{"isError":true,"content":[{"type":"text","text":"no window"}],"structuredContent":{"effect":"failed","summary":"no window"}}"#) { host in
            let click = try #require(try DriverToolCatalog.bundled.tools(named: ["click"], session: "s", host: host, trace: failed, describe: words).first)
            _ = try await click.call(arguments: GeneratedContent(json: #"{"x":1,"y":1}"#))
        }
        func shape(_ events: [ToolStepEvent]) -> [String] {
            events.map {
                switch $0 {
                case .started(_, let name, let argument): "start \(name) \(argument)"
                case .finished(_, let status, let result, _): "end \(status.rawValue) \(result)"
                case .child: "child"
                }
            }
        }
        #expect(shape(ranEvents.withLock { $0 }) == ["start click Clicking Save in Notes", "end done "])
        #expect(shape(refusedEvents.withLock { $0 }) == ["start click Clicking Save in Notes", "end failed No input was sent"])
        #expect(shape(failedEvents.withLock { $0 }) == ["start click Clicking Save in Notes", "end failed no window"])
    }

    @Test func aCancelAndAStopReachTheDriver() async {
        let backend = FakeBackend()
        let host = DriverHost(backend: backend)
        await host.cancelInFlight()
        await host.stop()
        #expect(backend.cancels == 1 && backend.stops == 1)
    }

    @Test func aCancelledCallEndsWithoutWaitingForTheDriver() async throws {
        let host = DriverHost(backend: FakeBackend(hold: true))
        let call = Task { try await host.call(name: "list_apps", arguments: .object([:])) }
        try await Task.sleep(for: .milliseconds(50))
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
    }

    @Test func callsQueueBehindEachOther() async throws {
        try await withFakeDriver { host in
            let apps = try #require(try DriverToolCatalog.bundled.tools(named: ["list_apps"], session: "s", host: host).first)
            let results = try await withThrowingTaskGroup(of: Bool.self) { group in
                for _ in 0..<5 { group.addTask { try await apps.call(arguments: GeneratedContent(json: "{}")).text.contains("list_apps") } }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(results == Array(repeating: true, count: 5))
        }
    }

    @Test func aBuildWithoutTheDriverIsATypedError() async {
        let host = DriverHost()
        await #expect(throws: ChatError.self) { try await host.call(name: "list_apps", arguments: .object([:])) }
    }
}

private actor SeenCalls {
    private(set) var calls: [(String, JSONValue)] = []
    func add(_ name: String, _ arguments: JSONValue) { calls.append((name, arguments)) }
}
