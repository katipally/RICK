import Darwin
import Foundation
import Testing
@testable import RChat
import RHome
@testable import RTools

@MainActor
struct ShellToolTests {
    @Test func aCommandThatOnlyReadsRunsWithoutACard() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(output: "a.txt\nb.txt\n") }
        #expect(try await h.shellTool.call(arguments: .init(command: "ls ~/Desktop | head -5")) == "exit 0\na.txt\nb.txt\n")
        _ = try await h.shellTool.call(arguments: .init(command: "find . -name '*.log' -exec stat -f %z {} \\;"))
        #expect(h.presenter.asked.isEmpty && h.process.specs.count == 2)
        let spec = try #require(h.process.specs.first)
        #expect(spec.executable == "/bin/zsh" && spec.arguments == ["-lc", "ls ~/Desktop | head -5"] && spec.directory == h.home && spec.timeout == .seconds(30))
    }

    @Test func creatingAFileInAUserFolderIsNotRatedAsOutwardOrDestructive() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        _ = try await h.shellTool.call(arguments: .init(command: "screencapture -x ~/Desktop/shot.png"))
        _ = try await h.shellTool.call(arguments: .init(command: "mkdir -p ~/Documents/shots && cp a.txt ~/Documents/shots/b.txt"))
        #expect(h.presenter.asked.map(\.risk) == [.system, .system])
        _ = try await h.shellTool.call(arguments: .init(command: "rm ~/Desktop/shot.png"))
        #expect(h.presenter.asked.last?.risk == .destructive)
    }

    @Test func aCommandThatChangesThingsAsksShowingTheExactCommandAndFolder() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        _ = try await h.shellTool.call(arguments: .init(command: "touch notes.txt"))
        let request = try #require(h.presenter.asked.first)
        #expect(request.key == "shell.run#system" && request.risk == .system && request.summary.hasSuffix("\ntouch notes.txt") && request.summary.contains(h.home.path))
        #expect(request.headline == "Run in \(h.home.path). Risk: Creates or changes files in this folder." && request.detail == "touch notes.txt")
        #expect(request.shownRisk == nil && request.badge == .system && request.risk.isHighStakes && request.isGrantable)
    }

    @Test func theCardNamesTheRiskAndShowsTheWholeCommandWithHiddenCharactersMadeVisible() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let long = "rm -rf build \\\n  --one-file-system && echo " + String(repeating: "x", count: 1500)
        _ = try await h.shellTool.call(arguments: .init(command: long))
        let rm = try #require(h.presenter.asked.first)
        #expect(rm.shownRisk == nil && rm.badge == .destructive)
        #expect(rm.risk == .destructive && rm.headline.contains("Risk: Can delete or overwrite files for good."))
        #expect(rm.detail == long.nonEmpty && rm.summary.count > 1500)
        _ = try await h.shellTool.call(arguments: .init(command: "touch safe\u{202E}evil\u{200B}"))
        #expect(h.presenter.asked[1].detail == "touch safe\\u{202E}evil\\u{200B}")
        #expect(h.process.specs[1].arguments == ["-lc", "touch safe\u{202E}evil\u{200B}"])
    }

    private func osascriptTool(_ h: Harness, granted: Bool) -> ShellTool {
        ShellTool(gate: h.gate, paths: h.paths, process: h.process, granted: { _ in granted }, bundleID: { $0 == "Notes" ? "com.apple.Notes" : nil })
    }

    @Test func osascriptTargetsAreParsedFromEveryFormAndUncertainWhenTheyCannotBe() throws {
        let h = Harness()
        defer { h.cleanUp() }
        func parse(_ command: String) -> (ids: [String], uncertain: Bool) {
            let found = AutomationConsent.targets(inShell: command, directory: h.home, bundleID: { $0 == "Notes" ? "com.apple.Notes" : nil })
            return (found.apps.map(\.id), found.uncertain)
        }
        #expect(parse("osascript -e 'tell application \"Notes\" to get name'") == (["com.apple.Notes"], false))
        #expect(parse("/usr/bin/osascript -e 'tell app \"Notes\" to get name'") == (["com.apple.Notes"], false))
        #expect(parse("osascript -e \"tell application \\\"Notes\\\" to get name\"") == (["com.apple.Notes"], false))
        #expect(parse("osascript -e 'tell application id \"com.t.A\"' -e 'tell application id \"com.t.A\"'") == (["com.t.A"], false))
        #expect(parse("osascript <<EOF\ntell application \"Notes\"\nget name\nend tell\nEOF") == (["com.apple.Notes"], false))
        #expect(parse("ls") == ([], false))
        #expect(parse("osascript -l JavaScript -e 'Application(\"Notes\").name()'").uncertain)
        #expect(parse("osascript -e 'tell application appName to get name'").uncertain)
        #expect(parse("osascript -e 'tell application \"Gone\" to get name'") == ([], true))
        #expect(parse("osascript -e 'beep'") == ([], false))
        #expect(parse("osascript -e 'display notification \"x\"'") == ([], false))
        try "tell application id \"com.t.File\"\nget name\nend tell".write(to: h.home.appending(path: "a.applescript"), atomically: true, encoding: .utf8)
        #expect(parse("osascript a.applescript") == (["com.t.File"], false))
        #expect(parse("osascript missing.scpt").uncertain)
    }

    @Test func aScriptReachesOsascriptByAnyRouteAndStillNamesItsApps() throws {
        let h = Harness()
        defer { h.cleanUp() }
        func parse(_ command: String) -> (ids: [String], uncertain: Bool) {
            let found = AutomationConsent.targets(inShell: command, directory: h.home, bundleID: { ["Notes": "com.apple.Notes", "Mail": "com.apple.mail"][$0] })
            return (found.apps.map(\.id), found.uncertain)
        }
        try "tell application \"Mail\" to get name".write(to: h.home.appending(path: "job.txt"), atomically: true, encoding: .utf8)
        try "tell application \"Mail\" to get name".write(to: h.home.appending(path: "job"), atomically: true, encoding: .utf8)
        #expect(parse("osascript job.txt") == (["com.apple.mail"], false))
        #expect(parse("/usr/bin/osascript job") == (["com.apple.mail"], false))
        #expect(parse("osascript < job.txt") == (["com.apple.mail"], false))
        #expect(parse("osascript -s o job.txt") == (["com.apple.mail"], false))
        #expect(parse("osascript -e 'tell application \"Notes\" to get name' extra.txt") == (["com.apple.Notes"], false))
        #expect(parse("cat job.txt | osascript").uncertain)
        #expect(parse("osascript -").uncertain)
        #expect(parse("osascript < missing.txt").uncertain)
        #expect(parse("osascript -e \"$(cat job.txt)\"").uncertain)
        #expect(parse("osascript -e \"tell application \\\"$APP\\\" to get name\"").uncertain)
        #expect(parse("osascript -e 'tell application \"System Events\" to get name of window 1 of process \"Mail\"'").ids.contains("com.apple.mail"))
        #expect(parse("osascript -e 'tell application \"System Events\" to get name of window 1 of process \"Ghost\"'").uncertain)
    }

    @Test func uiDrivingThroughOsascriptJXAOrAMouseCLIIsRefusedBeforeAnyCardOrRun() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let bad = ["osascript -e 'tell application \"System Events\" to click menu item \"Save\" of menu 1 of menu bar item \"File\" of menu bar 1 of process \"Word\"'",
                   "osascript -e 'tell application \"System Events\" to keystroke \"s\" using command down'",
                   "osascript -e 'tell application \"System Events\" to key code 36'",
                   "osascript -l JavaScript -e 'Application(\"System Events\").keystroke(\"a\")'",
                   "osascript -l JavaScript -e 'Application(\"System Events\").processes.byName(\"Word\").windows[0].buttons[0].click()'",
                   "osascript <<EOF\ntell application \"System Events\"\nset frontmost of process \"Word\" to true\nend tell\nEOF",
                   "cliclick c:100,200", "sudo /opt/homebrew/bin/cliclick m:1,1", "echo hi && xdotool click 1"]
        for command in bad {
            let result = try await h.shellTool.call(arguments: .init(command: command))
            #expect(result.hasPrefix("effect: refused\nhint: UI clicks and keystrokes go through the driver tools") && result.hasSuffix("refused: use_driver_tools"), "\(command)")
        }
        #expect(h.presenter.asked.isEmpty && h.process.specs.isEmpty)
    }

    @Test func plainAppAppleScriptAndWordsAroundAMouseCLIAreNotRefused() {
        for command in ["osascript -e 'tell application \"Excel\" to get name of active sheet'", "osascript -e 'tell application \"System Events\" to get name of every process'", "brew install cliclick", "which cliclick"] {
            #expect(!UIDriving.shell(command), "\(command)")
        }
    }

    @Test func anOsascriptCommandForAnAppWithoutAGrantReturnsNotGrantedWithoutRunning() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        for command in ["osascript -e 'tell application \"Notes\" to get name'", "osascript -e 'tell application id \"com.apple.Notes\" to get name'"] {
            let result = try await osascriptTool(h, granted: false).call(arguments: .init(command: command))
            #expect(result.hasPrefix("effect: automation_not_granted\nhint: Per-app control of ") && result.contains("driver tools on") && h.process.specs.isEmpty, "\(command)")
        }
    }

    @Test func anOsascriptStillNeedsTheAppsGrantWhetherItReadsOrWritesAndWhateverRouteItTook() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        try "tell application \"Mail\" to get name".write(to: h.home.appending(path: "job.txt"), atomically: true, encoding: .utf8)
        let tool = ShellTool(gate: h.gate, paths: h.paths, process: h.process, granted: { $0 == "com.apple.TextEdit" }, bundleID: { ["TextEdit": "com.apple.TextEdit", "Mail": "com.apple.mail", "Numbers": "com.apple.iWork.Numbers", "System Events": "com.apple.systemevents"][$0] })
        let blocked = ["osascript -e 'tell application \"Mail\" to get name of every account'", "osascript -e 'tell application \"Mail\" to delete message 1'",
                       "osascript -e 'tell application \"TextEdit\" to get name of every document' -e 'tell application \"Numbers\" to get name'",
                       "osascript job.txt", "osascript < job.txt", "/usr/bin/osascript <<EOF\ntell application \"Mail\"\nget name\nend tell\nEOF",
                       "osascript -e 'tell application \"System Events\" to get name of window 1 of process \"Mail\"'"]
        for command in blocked {
            let result = try await tool.call(arguments: .init(command: command))
            #expect(result.hasPrefix("effect: automation_not_granted") && h.process.specs.isEmpty, "\(command)")
        }
        h.process.reply { _ in ProcessResult(output: "Doc\n") }
        #expect(try await tool.call(arguments: .init(command: "osascript -e 'tell application \"TextEdit\" to get name of every document'")) == "exit 0\nDoc\n")
        #expect(h.presenter.asked.count == 4)
    }

    @Test func anOsascriptIsCutOffAfterTenSecondsWhateverTheCallerAsks() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(output: "Notes\n") }
        let command = "osascript -e 'tell application \"Notes\" to get name'"
        #expect(try await osascriptTool(h, granted: true).call(arguments: .init(command: command, timeout: 200)) == "exit 0\nNotes\n")
        _ = try await osascriptTool(h, granted: true).call(arguments: .init(command: command, timeout: 4))
        #expect(h.process.specs.map(\.timeout) == [.seconds(10), .seconds(4)] && h.process.specs.allSatisfy { $0.grace == .seconds(2) })
    }

    @Test func anOsascriptThatTimesOutNamesTheAppAndTellsTheModelNotToRetry() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(status: 137, timedOut: true) }
        let result = try await osascriptTool(h, granted: true).call(arguments: .init(command: "osascript -e 'tell application \"Notes\" to get name'"))
        #expect(result == "effect: app_unresponsive\nhint: Notes did not answer AppleEvents in 10 s; it may be blocked by a dialog or sheet, or a macOS permission prompt (Automation) may be waiting for the user to answer it. Do not retry scripts against it; use get_window_state to read its window, or tell the user.")
    }

    @Test func savingClosingOrMakingADocumentThroughShellIsRefusedWithTheSaveSheetRoute() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let bad = ["osascript -e 'tell application \"TextEdit\" to save document 1 in POSIX file \"/tmp/rick-probe/Rick test probe.rtf\"'",
                   "osascript -e 'tell application \"TextEdit\" to close front document saving no'",
                   "osascript -e 'tell application \"TextEdit\" to make new document'",
                   "osascript -e 'tell application \"TextEdit\" to set text of document 1 to \"hi\"'",
                   "osascript -e 'tell application \"TextEdit\" to open POSIX file \"/tmp/a.rtf\"'",
                   "osascript -l JavaScript -e 'Application(\"TextEdit\").documents[0].save()'",
                   "open -a TextEdit ~/Desktop/a.rtf", "open -a \"TextEdit\" a.rtf"]
        for command in bad {
            let result = try await h.shellTool.call(arguments: .init(command: command))
            #expect(result.hasPrefix("effect: refused\nhint: Use the driver tools for documents in TextEdit. To save into a folder, use the Save sheet: name field, then cmd+shift+G, type the folder path, Return, Save; then check the file exists.") && result.hasSuffix("refused: use_driver_tools"), "\(command)")
        }
        #expect(h.presenter.asked.isEmpty && h.process.specs.isEmpty)
    }

    @Test func readOnlyOsascriptQueriesAndNonDocumentCommandsAreNotTakenForDocumentWork() {
        for command in ["osascript -e 'tell application \"TextEdit\" to count documents'", "osascript -e 'tell application \"TextEdit\" to get name of window 1'",
                        "osascript -e 'tell application \"TextEdit\" to set n to name of document 1'", "osascript -e 'tell application \"TextEdit\" to get name of every document'",
                        "open -a Safari https://example.com", "open -a TextEdit", "open ~/Desktop/a.rtf", "ls ~/Documents", "git stash save wip"] {
            #expect(UIDriving.documents(inShell: command) == nil, "\(command)")
        }
    }

    @Test func anOsascriptThatNamesNoAppRunsEvenWithoutAGrant() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(output: "") }
        for command in ["osascript -e 'beep'", "osascript -e 'display notification \"x\"'"] {
            #expect(try await osascriptTool(h, granted: false).call(arguments: .init(command: command)) == "exit 0\n", "\(command)")
        }
        #expect(h.process.specs.count == 2)
    }

    @Test func anOsascriptTargetThatCannotBeCheckedIsRefusedWithGuidanceAndNeverRuns() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        for command in ["osascript -l JavaScript -e 'Application(\"Notes\").name()'", "osascript -e 'tell application appName to get name'"] {
            let result = try await osascriptTool(h, granted: true).call(arguments: .init(command: command))
            #expect(result.hasPrefix("effect: refused\nhint: osascript here does not name an app Rick can check") && result.contains("automation tool") && result.contains("driver tools") && h.process.specs.isEmpty, "\(command)")
        }
    }

    @Test func clampsTimeoutAndValidatesFolder() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        _ = try await h.shellTool.call(arguments: .init(command: "true", timeout: 9999))
        #expect(h.process.specs[0].timeout == .seconds(300))
        #expect(try await h.shellTool.call(arguments: .init(command: "true", directory: "~/nope")).contains("Working folder not found"))
        #expect(try await h.shellTool.call(arguments: .init(command: "  ")).contains("command"))
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func commandsTooLongToReviewAreRefusedBeforeAsking() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let refusal = try await h.shellTool.call(arguments: .init(command: "echo hi" + String(repeating: "\n", count: ShellTool.reviewableLines) + "rm -rf ~"))
        #expect(refusal.contains("too long") && refusal.contains("files write"))
        #expect(try await h.shellTool.call(arguments: .init(command: String(repeating: "a", count: ShellTool.reviewableCharacters + 1))).contains("too long"))
        #expect(h.presenter.asked.isEmpty && h.process.specs.isEmpty)
    }

    @Test func aHeredocOfAFewPagesIsStillReviewable() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let page = "cat > notes.txt <<'EOF'\n" + (1...60).map { "line \($0) " + String(repeating: "x", count: 40) }.joined(separator: "\n") + "\nEOF"
        #expect(page.count > 2000 && page.split(separator: "\n").count > 30)
        #expect(try await h.shellTool.call(arguments: .init(command: page)).hasPrefix("exit 0"))
        #expect(h.presenter.asked.count == 1 && h.process.specs.count == 1)
    }

    @Test func longOutputKeepsItsHeadAndItsEnd() {
        let result = ProcessResult(output: "HEAD" + String(repeating: "x", count: 1_000) + "mid", droppedBytes: 4_000, tail: String(repeating: "y", count: 500) + "error: build failed")
        let shown = ShellTool.windowed(result, characters: 100)
        #expect(shown.hasPrefix("HEAD") && shown.hasSuffix("error: build failed") && shown.contains("bytes omitted"))
        #expect(shown.count < 100 + 80)
        #expect(ShellTool.windowed(ProcessResult(output: "short"), characters: 100) == "short")
    }

    @Test func outputTheWindowCutsIsSavedWholeAndTheReplyNamesTheFile() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let folder = h.root.appending(path: "results")
        let gate = ToolGate(approver: h.approver, trace: h.trace, results: ResultBudget(contextTokens: 16_384, spill: ResultSpill(folder: folder)))
        h.process.reply { _ in ProcessResult(output: String(repeating: "x", count: 20_000), droppedBytes: 5_000, tail: String(repeating: "y", count: 30_000)) }
        let result = try await ShellTool(gate: gate, paths: h.paths, process: h.process).call(arguments: .init(command: "yes"))
        let line = try #require(result.split(separator: "\n").last.map(String.init))
        let path = try #require(line.hasPrefix("Full output saved at ") && line.hasSuffix("; read it with files read using offset.") ? String(line.dropFirst(21).dropLast(39)) : nil)
        let saved = try String(contentsOfFile: path, encoding: .utf8)
        #expect(result.hasPrefix("exit 0\nxxx") && result.contains("bytes omitted") && result.count <= gate.results.characters)
        #expect(saved == String(repeating: "x", count: 20_000) + String(repeating: "y", count: 5_000), "the tail overlaps the head, so only the bytes after the head are added")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
    }

    @Test func theShellRunsInsideTheSandboxWithTheWorkFolderOpenAndSecretsShut() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.settings.update { $0.shellSandbox = .standard }
        h.process.reply { _ in ProcessResult(output: "ok") }
        _ = try await h.shellTool.call(arguments: .init(command: "ls"))
        let spec = try #require(h.process.specs.first)
        #expect(spec.executable == ShellSandbox.executable && spec.arguments.prefix(1) == ["-p"] && spec.arguments.suffix(3) == ["/bin/zsh", "-lc", "ls"])
        #expect(spec.environment?["RICK_SANDBOX"] == "standard" && spec.directory == h.home)
        let profile = spec.arguments[1]
        #expect(profile.contains("(subpath \"\(FilePaths.canonical(h.home.appending(path: "Rick")).path)\")") && profile.contains("\(FilePaths.canonical(h.home).path)/.ssh"))
        #expect(!profile.contains("(subpath \"\(FilePaths.canonical(h.home).path)\")"), "home as the working folder opens nothing")
    }

    @Test func aBlockedRunAsksToRunOutsideAtHighRiskAndRunsItOnceWhenAllowed() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        try h.settings.update { $0.shellSandbox = .standard; $0.approvalMode = .auto }
        h.process.reply { $0.executable == ShellSandbox.executable ? ProcessResult(status: 1, output: "touch: x: Operation not permitted") : ProcessResult(output: "done") }
        #expect(try await h.shellTool.call(arguments: .init(command: "touch ~/Desktop/x")) == "exit 0\ndone")
        let card = try #require(h.presenter.asked.first)
        #expect(h.presenter.asked.count == 1 && card.key == "shell.unsandboxed#system" && card.risk == .system && card.askEveryTime && card.alwaysAsk, "Auto mode still asks")
        #expect(h.process.specs.map(\.executable) == [ShellSandbox.executable, "/bin/zsh"])
    }

    @Test func aDeclinedOutsideRunLeavesTheBlockedResultWithANote() async throws {
        let h = Harness([.allowOnce, .deny])
        defer { h.cleanUp() }
        try h.settings.update { $0.shellSandbox = .standard }
        h.process.reply { _ in ProcessResult(status: 1, output: "touch: x: Operation not permitted") }
        let result = try await h.shellTool.call(arguments: .init(command: "touch ~/Desktop/x"))
        #expect(result.hasPrefix("exit 1\ntouch: x: Operation not permitted") && result.contains("not allowed"))
        #expect(h.process.specs.count == 1)
    }

    @Test func anUnattendedRunIsStrictAndNeverRunsOutsideEvenOnAuto() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.settings.update { $0.shellSandbox = .standard; $0.approvalMode = .auto; $0.sentinelMode = .off }
        h.approver.setUnattended("run", true)
        h.process.reply { _ in ProcessResult(status: 1, output: "curl: (6) Could not resolve host: example.com") }
        let gate = ToolGate(approver: h.approver, trace: h.trace, results: ResultBudget(contextTokens: 16_384), taskID: "run")
        let result = try await ShellTool(gate: gate, paths: h.paths, process: h.process).call(arguments: .init(command: "curl https://example.com"))
        #expect(result.contains("not allowed") && h.presenter.asked.isEmpty)
        #expect(h.process.specs.count == 1 && h.process.specs[0].environment?["RICK_SANDBOX"] == "strict")
    }

    @Test func offRunsTheShellDirectly() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(status: 1, output: "Operation not permitted") }
        _ = try await h.shellTool.call(arguments: .init(command: "chmod 600 /x"))
        #expect(h.process.specs.map(\.executable) == ["/bin/zsh"] && !h.presenter.asked.contains { $0.action == "unsandboxed" })
    }

    @Test func truncatesLongOutputWithAHint() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(output: String(repeating: "x", count: 20_000), droppedBytes: 5_000) }
        let result = try await h.shellTool.call(arguments: .init(command: "yes"))
        #expect(result.count < Page.characters + 200 && result.contains("[... 19000 bytes omitted. Narrow it with grep, head or tail ...]"))
        h.process.reply { _ in ProcessResult(status: 2, output: "boom") }
        #expect(try await h.shellTool.call(arguments: .init(command: "false")) == "exit 2\nboom")
    }

    @Test func reportsATimeoutPlainly() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(status: 137, output: "partial", timedOut: true) }
        #expect(try await h.shellTool.call(arguments: .init(command: "sleep 99", timeout: 5)) == "Timed out after 5s and was killed.\npartial")
    }
}

struct LiveProcessTests {
    let runner = LiveProcessRunner()
    let zsh = "/bin/zsh"

    func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }
    func waitUntilDead(_ pid: pid_t) async -> Bool {
        for _ in 0..<60 { if !alive(pid) { return true }; try? await Task.sleep(for: .milliseconds(50)) }
        return false
    }
    func pidFile() -> URL { FileManager.default.temporaryDirectory.appending(path: "rick-pid-\(UUID().uuidString)") }
    func readPID(_ file: URL) async -> pid_t? {
        for _ in 0..<100 {
            if let text = try? String(contentsOf: file, encoding: .utf8), let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return pid }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    @Test func capturesOutputStatusAndStderr() async throws {
        let ok = try await runner.run(ProcessSpec(zsh, ["-c", "echo out; echo err >&2"]))
        #expect(ok.status == 0 && ok.output == "out\nerr\n" && !ok.timedOut)
        let failed = try await runner.run(ProcessSpec(zsh, ["-c", "exit 3"]))
        #expect(failed.status == 3)
        let folder = try await runner.run(ProcessSpec(zsh, ["-c", "pwd -P"], directory: URL(fileURLWithPath: "/private/tmp")))
        #expect(folder.output == "/private/tmp\n")
    }

    @Test func capsBufferedOutputAndCountsWhatWasDropped() async throws {
        let result = try await runner.run(ProcessSpec(zsh, ["-c", "head -c 100000 /dev/zero | tr '\\0' x"], maxBytes: 1000))
        #expect(result.output.count == 1000 && result.droppedBytes == 99_000)
    }

    @Test func missingExecutableThrowsInsteadOfHanging() async {
        await #expect(throws: (any Error).self) { try await runner.run(ProcessSpec("/nonexistent/tool")) }
    }

    @Test func aTimeoutWithGraceTerminatesFirstThenKillsWhatIgnoresIt() async throws {
        let polite = try await runner.run(ProcessSpec(zsh, ["-c", "trap 'echo got-term; exit 0' TERM; sleep 60 & wait"], timeout: .seconds(1), grace: .seconds(5)))
        #expect(polite.timedOut && polite.output.contains("got-term"))
        let started = ContinuousClock.now
        let stubborn = try await runner.run(ProcessSpec(zsh, ["-c", "trap '' TERM; while true; do sleep 1; done"], timeout: .seconds(1), grace: .seconds(1)))
        #expect(stubborn.timedOut && stubborn.status == 128 + SIGKILL && ContinuousClock.now - started < .seconds(8))
    }

    @Test func timeoutKillsTheWholeProcessGroup() async throws {
        let file = pidFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let started = ContinuousClock.now
        let result = try await runner.run(ProcessSpec(zsh, ["-c", "sleep 60 & echo $! > \(file.path); wait"], timeout: .seconds(1)))
        #expect(result.timedOut && ContinuousClock.now - started < .seconds(10))
        let child = try #require(await readPID(file))
        #expect(await waitUntilDead(child), "the sleep child must die with its shell")
    }

    @Test func cancelKillsTheProcessGroup() async throws {
        let file = pidFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let task = Task { [runner, zsh] in try await runner.run(ProcessSpec(zsh, ["-c", "sleep 60 & echo $! > \(file.path); wait"], timeout: .seconds(120))) }
        let child = try #require(await readPID(file))
        #expect(alive(child))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await waitUntilDead(child), "cancelling must kill the sleep child, not just the shell")
    }

    @Test func loginShellRunsUserCommands() async throws {
        let result = try await runner.run(ProcessSpec("/bin/zsh", ["-lc", "echo $((6*7))"], timeout: .seconds(20)))
        #expect(result.output.hasSuffix("42\n") && result.status == 0)
    }

    @Test func aDaemonHoldingThePipeDoesNotHoldTheCall() async throws {
        let started = ContinuousClock.now
        let result = try await runner.run(ProcessSpec(zsh, ["-c", "echo hi; sleep 4 &"], timeout: .seconds(30)))
        #expect(result.output == "hi\n" && result.status == 0 && !result.timedOut)
        #expect(ContinuousClock.now - started < .seconds(3))
    }
}
