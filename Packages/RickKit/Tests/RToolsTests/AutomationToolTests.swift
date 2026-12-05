import Foundation
import Testing
import os
@testable import RChat
@testable import RTools

@MainActor
struct AutomationToolTests {
    func tool(_ h: Harness, opened: OpenedURLs = OpenedURLs(), granted: Bool = true, sheet: Bool = false) -> AutomationTool {
        AutomationTool(gate: h.gate, process: h.process, locate: { _ in URL(fileURLWithPath: "/Applications/Notes.app") }, open: { opened.add($0) }, granted: { _ in granted }, hasSheet: { _ in sheet })
    }

    @Test func anAppWithAnOpenSheetIsNotScriptedAndGetsTheDocumentHint() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let result = try await tool(h, sheet: true).call(arguments: .init(action: .script, app: "com.apple.Notes", script: "get name of every note"))
        #expect(result.hasPrefix("effect: refused\nhint: com.apple.Notes has a sheet or dialog open") && result.contains(UIDriving.documentHint("com.apple.Notes")))
        #expect(h.presenter.asked.isEmpty && h.process.specs.isEmpty)
    }

    @Test func filterRejectsUIDrivingAndFocusSteals() {
        let bad = ["activate", "reopen", "set frontmost of window 1 to true", "tell application \"System Events\" to keystroke \"a\"", "key code 36",
                   "click button 1", "get UI elements", "do shell script \"ls\"", "ACTIVATE", "tell application id \"com.apple.systemevents\" to get name"]
        for script in bad { #expect(ScriptFilter.violation(script, app: "com.apple.Notes") != nil, "\(script)") }
        #expect(ScriptFilter.violation("get name", app: "com.apple.systemevents") != nil)
    }

    @Test func systemEventsUIScriptsGetTheTypedUseComputerRefusal() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        for script in ["tell application \"System Events\" to click menu item \"Save\" of menu 1 of menu bar item \"File\" of menu bar 1", "tell application \"System Events\" to keystroke \"a\"", "tell application \"System Events\" to key code 36", "Application(\"System Events\").keystroke(\"a\")", "click button 1"] {
            let result = try await tool(h).call(arguments: .init(action: .script, app: "com.apple.Word", script: script))
            #expect(result.hasPrefix("effect: refused\nhint: UI clicks and keystrokes go through the driver tools") && result.hasSuffix("refused: use_driver_tools"), "\(script)")
        }
        #expect(h.presenter.asked.isEmpty && h.process.specs.isEmpty)
        #expect(!UIDriving.scripting("tell application \"excel\" to get name"))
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
        #expect(spec.executable == "/usr/bin/osascript" && spec.arguments[1] == "tell application id \"com.apple.Notes\"\nwith timeout of 10 seconds\nmake new note\nend timeout\nend tell")
        #expect(spec.timeout == .seconds(13) && spec.grace == .seconds(2))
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

    @Test func aPermissionErrorFromMacOSIsTheSameNotGrantedResult() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(status: 1, output: "execution error: Not authorized to send Apple events to Notes. (-1743)") }
        let result = try await tool(h).call(arguments: .init(action: .script, app: "com.apple.Notes", script: "get name"))
        #expect(result.hasPrefix("effect: automation_not_granted\nhint: Per-app control of com.apple.Notes is off") && result.contains("driver tools on com.apple.Notes"))
    }

    @Test func anAppWithoutAGrantReturnsNotGrantedBeforeAnyCardOrScript() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let result = try await tool(h, granted: false).call(arguments: .init(action: .script, app: "com.apple.Notes", script: "get name"))
        #expect(result.hasPrefix("effect: automation_not_granted\nhint: Per-app control of com.apple.Notes is off") && result.contains("Speed up apps"))
        #expect(h.presenter.asked.isEmpty && h.process.specs.isEmpty)
    }

    @Test func theGateReadsOnlyMacOSAndAGrantSeenEarlierForAnAppThatIsNotRunning() throws {
        let defaults = try #require(UserDefaults(suiteName: "AutomationConsentTests.\(UUID().uuidString)"))
        func gate(_ id: String, _ state: AutomationConsent) -> Bool { AutomationConsent.granted(id, state: { _ in state }, defaults: defaults) }
        #expect(!gate("com.t.A", .unknown), "never seen, not running")
        #expect(gate("com.t.A", .granted))
        #expect(gate("com.t.A", .unknown), "seen granted, now not running")
        #expect(!gate("com.t.B", .undetermined) && !gate("com.t.B", .unknown))
        #expect(!gate("com.t.A", .denied), "a denial drops the record")
        #expect(!gate("com.t.A", .unknown))
        #expect(gate("com.t.A", .granted) && !gate("com.t.A", .undetermined) && !gate("com.t.A", .unknown), "a reset drops it too")
    }

    @Test func theNotGrantedResultNamesTheAppTheCardAndTheNextStep() {
        let asked = OSAllocatedUnfairLock(initialState: [[String]]())
        let observer = NotificationCenter.default.addObserver(forName: AutomationConsent.needed, object: nil, queue: nil) { note in
            let info = note.userInfo as? [String: String] ?? [:]
            asked.withLock { $0.append([info[AutomationConsent.bundleIDKey] ?? "", info[AutomationConsent.nameKey] ?? ""]) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        #expect(AutomationConsent.notGrantedReply("Mail", bundleID: "com.apple.mail") == "effect: automation_not_granted\nhint: Per-app control of Mail is off, so nothing was run. Do this with the driver tools on Mail; it works on any app. The user can turn control on in Settings > Privacy > Speed up apps. Rick now shows the user a card to allow it: tell them, and wait for them before scripting Mail again, or go on with the driver tools.")
        #expect(AutomationConsent.notGrantedReply("System Events", bundleID: "com.apple.systemevents", use: "System Settings").contains("driver tools on System Settings;"))
        let seen = asked.withLock { $0 }
        #expect(seen.contains(["com.apple.mail", "Mail"]) && seen.contains(["com.apple.systemevents", "System Events"]))
        #expect(!AutomationConsent.notGrantedHint("Mail").contains("Do not ask"))
    }

    private struct Throwing: ProcessRunning {
        let error: any Error
        func run(_ spec: ProcessSpec) async throws -> ProcessResult { throw error }
    }

    @Test func stoppedScriptPropagatesCancellationButALaunchFailureIsAHint() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let args = AutomationArguments(action: .script, app: "com.apple.Notes", script: "get name")
        let stopped = AutomationTool(gate: h.gate, process: Throwing(error: CancellationError()), locate: { _ in nil }, open: { _ in }, granted: { _ in true }, hasSheet: { _ in false })
        await #expect(throws: CancellationError.self) { try await stopped.call(arguments: args) }
        let broken = AutomationTool(gate: h.gate, process: Throwing(error: CocoaError(.fileNoSuchFile)), locate: { _ in nil }, open: { _ in }, granted: { _ in true }, hasSheet: { _ in false })
        #expect(try await broken.call(arguments: args) == "effect: failed\nhint: Could not start osascript.")
    }

    @Test func aScriptTheAppNeverAnswersReturnsTheTypedUnresponsiveResult() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let message = "effect: app_unresponsive\nhint: com.apple.Notes did not answer AppleEvents in 10 s; it may be blocked by a dialog or sheet, or a macOS permission prompt (Automation) may be waiting for the user to answer it. Do not retry scripts against it; use get_window_state to read its window, or tell the user."
        for reply in [ProcessResult(status: 137, timedOut: true), ProcessResult(status: 1, output: "execution error: Notes got an error: AppleEvent timed out. (-1712)")] {
            h.process.reply { _ in reply }
            #expect(try await tool(h).call(arguments: .init(action: .script, app: "com.apple.Notes", script: "get name")) == message)
        }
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
