import Foundation
import Testing
@testable import RChat
@testable import RTools

@MainActor
struct AutomationToolTests {
    func tool(_ h: Harness, opened: OpenedURLs = OpenedURLs()) -> AutomationTool {
        AutomationTool(gate: h.gate, process: h.process, locate: { _ in URL(fileURLWithPath: "/Applications/Notes.app") }, open: { opened.add($0) })
    }

    @Test func filterRejectsUIDrivingAndFocusSteals() {
        let bad = ["activate", "reopen", "set frontmost of window 1 to true", "tell application \"System Events\" to keystroke \"a\"", "key code 36",
                   "click button 1", "get UI elements", "do shell script \"ls\"", "ACTIVATE", "tell application id \"com.apple.systemevents\" to get name"]
        for script in bad { #expect(ScriptFilter.violation(script, app: "com.apple.Notes") != nil, "\(script)") }
        #expect(ScriptFilter.violation("get name", app: "com.apple.systemevents") != nil)
    }

    @Test func filterIgnoresWordsInTextAndComments() {
        #expect(ScriptFilter.violation("make new note with properties {body:\"please activate and click\"} -- activate later", app: "com.apple.Notes") == nil)
        #expect(ScriptFilter.violation("get name of every note", app: "com.apple.Notes") == nil)
    }

    @Test func onlyPureReadsSkipTheCard() {
        let notes = ScriptTerms(nouns: ["note", "name"], verbs: ["delete"])
        #expect(ScriptFilter.readsOnly("get name of every note\nreturn count of notes", app: "com.apple.Notes", terms: notes))
        #expect(!ScriptFilter.readsOnly("delete note 1", app: "com.apple.Notes", terms: notes))
        #expect(!ScriptFilter.readsOnly("get name\ndelete note 1", app: "com.apple.Notes", terms: notes))
        #expect(!ScriptFilter.readsOnly("get name of every note", app: "com.apple.Notes"))
    }

    @Test func refusedScriptNeverAsksOrRuns() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let result = try await tool(h).call(arguments: .init(action: .script, app: "com.apple.Notes", script: "activate"))
        #expect(result.hasPrefix("effect: refused\nhint: ") && h.presenter.asked.isEmpty && h.process.specs.isEmpty)
    }

    @Test func mutatingScriptAsksThenReturnsDone() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(output: "note id 7\n") }
        let result = try await tool(h).call(arguments: .init(action: .script, app: "com.apple.Notes", script: "make new note"))
        #expect(result == "effect: done\nnote id 7" && h.presenter.asked.first?.risk == .system)
        let spec = try #require(h.process.specs.first)
        #expect(spec.executable == "/usr/bin/osascript" && spec.arguments[1] == "tell application id \"com.apple.Notes\"\nmake new note\nend tell")
    }

    @Test func readScriptRunsWithoutAsking() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { $0.executable == "/usr/bin/sdef" ? ProcessResult(output: "<class name=\"note\" plural=\"notes\"/>") : ProcessResult(output: "3") }
        #expect(try await tool(h).call(arguments: .init(action: .script, app: "com.apple.Notes", script: "return count of notes")) == "effect: done\n3")
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func readScriptWithAnUnknownWordOrWithoutADictionaryAsks() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(status: 1, output: "no sdef") }
        _ = try await tool(h).call(arguments: .init(action: .script, app: "com.apple.Notes", script: "return count of zzz_notes_q"))
        #expect(h.presenter.asked.count == 1)
    }

    @Test func rawCodeAndCommentTrickScriptsAreRefusedBeforeAnyCard() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        for script in ["return \u{AB}event sysoexec\u{BB} \"id\"", "-- say \"hi\ndo shell script \"id\"\n-- end\"", "return |do shell script| \"id\"", "read POSIX file \"/etc/hosts\""] {
            #expect(try await tool(h).call(arguments: .init(action: .script, app: "com.apple.Notes", script: script)).hasPrefix("effect: refused"), "\(script)")
        }
        #expect(h.presenter.asked.isEmpty && h.process.specs.isEmpty)
    }

    @Test func rawCodeAndPipeEscapesInsideAnAppScriptAreRefusedWithoutRunningAnything() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let json = #"{"script":"return name\n\u00abevent sysoexec\u00bb \"touch /tmp/rick-pwned\""}"#
        let decoded = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String])
        for script in [try #require(decoded["script"]), "return name\n<<event sysoexec>> \"touch /tmp/rick-pwned\"", "return name\n|do shell script| \"touch /tmp/rick-pwned\""] {
            #expect(try await tool(h).call(arguments: .init(action: .script, app: "com.apple.Music", script: script)).hasPrefix("effect: refused"), "\(script)")
        }
        #expect(h.presenter.asked.isEmpty && h.process.specs.isEmpty)
    }

    @Test func finderDeletesWhoseCountIsUnknownAskEvenOnAuto() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        try h.settings.update { $0.approvalMode = .auto }
        let scripts = ["delete selection", "move the selection to trash", "repeat with f in (get selection)\ndelete f\nend repeat", "delete every item of folder \"Old\" of home", "delete (items of folder \"Old\" of home)", "delete file \"a.txt\" of home"]
        for script in scripts { _ = try await tool(h).call(arguments: .init(action: .script, app: "com.apple.finder", script: script)) }
        #expect(h.presenter.asked.map(\.alwaysAsk) == [true, true, true, true, true], "one named file stays silent")
    }

    @Test func automationPermissionErrorIsAPlainRefusal() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(status: 1, output: "execution error: Not authorized to send Apple events to Notes. (-1743)") }
        let result = try await tool(h).call(arguments: .init(action: .script, app: "com.apple.Notes", script: "get name"))
        #expect(result.hasPrefix("effect: refused\nhint: Rick is not allowed to control com.apple.Notes") && result.contains("Automation"))
    }

    private struct Throwing: ProcessRunning {
        let error: any Error
        func run(_ spec: ProcessSpec) async throws -> ProcessResult { throw error }
    }

    @Test func stoppedScriptPropagatesCancellationButALaunchFailureIsAHint() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let args = AutomationArguments(action: .script, app: "com.apple.Notes", script: "get name")
        let stopped = AutomationTool(gate: h.gate, process: Throwing(error: CancellationError()), locate: { _ in nil }, open: { _ in })
        await #expect(throws: CancellationError.self) { try await stopped.call(arguments: args) }
        let broken = AutomationTool(gate: h.gate, process: Throwing(error: CocoaError(.fileNoSuchFile)), locate: { _ in nil }, open: { _ in })
        #expect(try await broken.call(arguments: args) == "effect: failed\nhint: Could not start osascript.")
    }

    @Test func otherScriptErrorsFailWithAHint() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(status: 1, output: "syntax error (-2740)") }
        #expect(try await tool(h).call(arguments: .init(action: .script, app: "com.apple.Notes", script: "get name")) == "effect: failed\nhint: syntax error (-2740)")
    }

    @Test func sdefIsTrimmedToNamesCommandsFirst() {
        let xml = """
        <dictionary><suite name="S">
        <class name="note" code="x"><property name="name" code="pnam"/><property name="body" code="body"/></class>
        <command name="make" code="corecrel"><parameter name="new" code="kocl"/><parameter name="at" code="insh"/></command>
        <command name="count" code="corecnte"/>
        </suite></dictionary>
        """
        #expect(SdefSummary.rows(xml) == ["command make: new, at", "command count", "class note: name, body"])
        #expect(SdefSummary.rows("not xml").isEmpty)
    }

    @Test func dictionaryReadsWithoutAskingAndStaysInBudget() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(output: (0..<2000).map { "<command name=\"verb\($0)\" code=\"x\"/>" }.joined()) }
        let result = try await tool(h).call(arguments: .init(action: .dictionary, app: "com.apple.Notes"))
        #expect(result.hasPrefix("effect: done\ncommand verb0") && result.contains("More available") && result.count <= h.gate.results.characters + 200 && h.presenter.asked.isEmpty)
        #expect(h.process.specs.first?.arguments == ["/Applications/Notes.app"])
        h.process.reply { _ in ProcessResult(status: 1, output: "no sdef") }
        #expect(try await tool(h).call(arguments: .init(action: .dictionary, app: "com.apple.Notes")).hasPrefix("effect: failed\nhint: "))
    }

    @Test func openURLAsksThenOpensInTheBackground() async throws {
        let h = Harness([.allowOnce, .deny])
        defer { h.cleanUp() }
        let opened = OpenedURLs()
        let tool = tool(h, opened: opened)
        #expect(try await tool.call(arguments: .init(action: .openURL, url: "things:///add?title=Milk")) == "effect: done\nOpened in the background.")
        #expect(opened.urls == ["things:///add?title=Milk"] && h.presenter.asked.first?.risk == .externalEffect)
        #expect(try await tool.call(arguments: .init(action: .openURL, url: "obsidian://new")).contains("Declined"))
        #expect(try await tool.call(arguments: .init(action: .openURL, url: "file:///bin/ls")).hasPrefix("effect: refused"))
        #expect(opened.urls.count == 1)
    }
}

final class OpenedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var urls: [String] { lock.withLock { stored } }
    func add(_ url: URL) { lock.withLock { stored.append(url.absoluteString) } }
}
