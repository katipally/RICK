import Foundation
import RComputer
import Testing
@testable import RChat
@testable import RTools

@MainActor
struct SmallToolTests {
    @Test func clipboardReadsFreelyAndWritesWithApproval() async throws {
        let h = Harness([.allowOnce, .deny])
        defer { h.cleanUp() }
        let tool = ClipboardTool(gate: h.gate, pasteboard: h.pasteboard)
        #expect(try await tool.call(arguments: .init(action: .read)) == "The clipboard has no text.")
        #expect(try await tool.call(arguments: .init(action: .write, text: "hello")) == "Copied 5 characters.")
        #expect(try await tool.call(arguments: .init(action: .write, text: "nope")).contains("Declined"))
        #expect(h.pasteboard.read() == "hello")
        h.pasteboard.write(String(repeating: "z", count: 9000))
        let page = try await tool.call(arguments: .init(action: .read))
        #expect(page.contains("[more available: 3000 characters left. Call again with offset=6000]"))
        #expect(try await tool.call(arguments: .init(action: .write)).contains("text"))
        #expect(h.presenter.asked.map(\.key) == ["clipboard.write", "clipboard.write"])
    }

    @Test func notifyNeedsNoApproval() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let tool = NotifyTool(gate: h.gate, notifier: h.notifier)
        #expect(try await tool.call(arguments: .init(title: "Tea ready", body: "Steeped")) == "Notification shown.")
        #expect(try await tool.call(arguments: .init(title: " ")).contains("title"))
        #expect(h.notifier.titles == ["Tea ready"] && h.presenter.asked.isEmpty)
    }

    func appsTool(_ h: Harness) -> AppsTool {
        h.workspace.apps = [AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 50), AppInfo(name: "Rick", bundleID: "com.rick.app", pid: 1), AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 70)]
        return AppsTool(gate: h.gate, workspace: h.workspace, paths: h.paths, ownPID: 1)
    }

    @Test func appsPointsAnAppToBeOperatedAtComputerLaunch() {
        let h = Harness()
        defer { h.cleanUp() }
        #expect(appsTool(h).description.contains("computer launch"))
    }

    @Test func appsListsWithoutAsking() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        #expect(try await appsTool(h).call(arguments: .init(action: .list)) == "Notes | com.apple.Notes\nRick | com.rick.app\nSafari | com.apple.Safari")
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func openingASensitiveAppAsksByNameBundleOrUserList() async throws {
        let h = Harness([.allowOnce, .allowOnce, .deny])
        defer { h.cleanUp() }
        SensitiveApps.useExtra { ["com.acme.books"] }
        defer { SensitiveApps.useExtra { [] } }
        let tool = appsTool(h)
        h.workspace.apps.append(AppInfo(name: "Acme Books", bundleID: "com.acme.books", pid: 90))
        #expect(try await tool.call(arguments: .init(action: .open, target: "Notes")) == "Opened Notes.")
        #expect(h.presenter.asked.isEmpty)
        #expect(try await tool.call(arguments: .init(action: .open, target: "1Password")) == "Opened 1Password.")
        #expect(try await tool.call(arguments: .init(action: .open, target: "Acme Books")) == "Opened Acme Books.")
        #expect(try await tool.call(arguments: .init(action: .open, target: "Chase Bank")).contains("Declined"))
        #expect(h.presenter.asked.map(\.risk) == [.reversibleWrite, .reversibleWrite, .reversibleWrite] && h.presenter.asked[1].summary == "Open Acme Books")
        #expect(h.workspace.launched == ["Notes", "1Password", "Acme Books"])
    }

    @Test func appsOpenRunsWithoutACardAndQuitAsks() async throws {
        let h = Harness([.allowOnce, .deny])
        defer { h.cleanUp() }
        let tool = appsTool(h)
        #expect(try await tool.call(arguments: .init(action: .open, target: "Safari")) == "Opened Safari.")
        #expect(try await tool.call(arguments: .init(action: .quit, target: "com.apple.notes")) == "Asked Notes to quit.")
        _ = try await tool.call(arguments: .init(action: .quit, target: "Safari"))
        #expect(h.workspace.launched == ["Safari"] && h.workspace.terminated == [70])
        #expect(h.presenter.asked.map(\.key) == ["apps.quit", "apps.quit"])
        #expect(h.log.statuses == [.done, .done, .denied])
    }

    @Test func appsCannotQuitRickOrAbsentApps() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let tool = appsTool(h)
        #expect(try await tool.call(arguments: .init(action: .quit, target: "Rick")).contains("not running, or is Rick"))
        #expect(try await tool.call(arguments: .init(action: .quit, target: "Pages")).contains("not running"))
        #expect(try await tool.call(arguments: .init(action: .open)).contains("target"))
        #expect(h.workspace.terminated.isEmpty)
    }

    @Test func openURLAcceptsWebLinksPathsAndBareDomainsOnly() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let tool = appsTool(h)
        try Data("x".utf8).write(to: h.home.appending(path: "cv.pdf"))
        _ = try await tool.call(arguments: .init(action: .openURL, target: "https://swift.org"))
        _ = try await tool.call(arguments: .init(action: .openURL, target: "~/cv.pdf"))
        _ = try await tool.call(arguments: .init(action: .openURL, target: "apple.com/mac"))
        #expect(try await tool.call(arguments: .init(action: .openURL, target: "javascript:alert(1)")).contains("Only web"))
        #expect(try await tool.call(arguments: .init(action: .openURL, target: "file:///etc/passwd")).contains("Only web"))
        #expect(h.workspace.opened.map(\.absoluteString) == ["https://swift.org", h.home.appending(path: "cv.pdf").absoluteString, "https://apple.com/mac"])
    }

    @Test func shortcutsListFilterAndRunWithInputAndOutput() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let tool = ShortcutsTool(gate: h.gate, process: h.process, scratch: h.root)
        h.process.reply { spec in
            if spec.arguments == ["list"] { return ProcessResult(output: "Morning Routine\nResize Image\nLog Water\n") }
            let args = spec.arguments
            if let out = args.firstIndex(of: "--output-path"), let inIndex = args.firstIndex(of: "--input-path") {
                let input = (try? String(contentsOfFile: args[inIndex + 1], encoding: .utf8)) ?? ""
                try? Data("got: \(input)".utf8).write(to: URL(fileURLWithPath: args[out + 1]))
            }
            return ProcessResult()
        }
        #expect(try await tool.call(arguments: .init(action: .list)) == "Morning Routine\nResize Image\nLog Water")
        #expect(try await tool.call(arguments: .init(action: .list, name: "water")) == "Log Water")
        #expect(try await tool.call(arguments: .init(action: .run, name: "Log Water", input: "500 ml")) == "got: 500 ml")
        let run = try #require(h.process.specs.last)
        #expect(run.executable == "/usr/bin/shortcuts" && run.arguments.prefix(2) == ["run", "Log Water"])
        #expect(h.presenter.asked.map(\.key) == ["shortcuts.run#externalEffect"] && h.presenter.asked[0].summary.contains("500 ml"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: h.root.path).sorted() == ["home"], "the shortcut's scratch folder is removed")
    }

    @Test func shortcutFailuresAndEmptyOutputAreShort() async throws {
        let h = Harness([.allowOnce, .allowOnce, .deny])
        defer { h.cleanUp() }
        let tool = ShortcutsTool(gate: h.gate, process: h.process, scratch: h.root)
        h.process.reply { _ in ProcessResult(status: 1, output: "Error: Couldn't find shortcut") }
        #expect(try await tool.call(arguments: .init(action: .run, name: "Nope")).contains("Shortcut failed: Error: Couldn't find"))
        h.process.reply { _ in ProcessResult() }
        #expect(try await tool.call(arguments: .init(action: .run, name: "Quiet")) == "Shortcut ran. It returned no text.")
        _ = try await tool.call(arguments: .init(action: .run, name: "Denied"))
        #expect(try await tool.call(arguments: .init(action: .run)).contains("name"))
        #expect(h.log.statuses == [.failed, .done, .denied, .failed])
    }

    @Test func mailSendShowsRecipientSubjectAndBodyThenPassesThemAsData() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let tool = MailTool(gate: h.gate, script: AppleScript(process: h.process))
        let body = "Hi \"Sam\", \\ quotes & backslashes stay data.\n-- Yash"
        let result = try await tool.call(arguments: .init(action: .send, to: "sam@example.com, lee@example.org", subject: "-Lunch?", body: body))
        #expect(result == "Sent to sam@example.com, lee@example.org.")
        let request = try #require(h.presenter.asked.first)
        #expect(request.risk == .externalEffect && request.summary.contains("To: sam@example.com, lee@example.org") && request.summary.contains("Subject: -Lunch?") && request.summary.contains("Hi \"Sam\""))
        let spec = try #require(h.process.specs.first)
        #expect(spec.executable == "/usr/bin/osascript" && spec.arguments[0] == "-e" && spec.arguments[2] == "--")
        #expect(Array(spec.arguments.dropFirst(3)) == ["-Lunch?", body, "sam@example.com", "lee@example.org"])
        #expect(!spec.arguments[1].contains("Lunch") && !spec.arguments[1].contains("sam@"), "user text must never be spliced into the script")
    }

    @Test func mailSendRejectsBadRecipientsBeforeAsking() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tool = MailTool(gate: h.gate, script: AppleScript(process: h.process))
        for to in ["Mom", "", "a@b", "a@b.co; Mom", (1...11).map { "u\($0)@x.io" }.joined(separator: ",")] {
            #expect(try await tool.call(arguments: .init(action: .send, to: to, subject: "s", body: "b")).contains("email addresses"), "\(to)")
        }
        #expect(try await tool.call(arguments: .init(action: .send, to: "a@b.co", body: "b")).contains("subject"))
        #expect(h.presenter.asked.isEmpty && h.process.specs.isEmpty)
    }

    @Test func mailInboxIsReadOnlyFilteredAndMarksUnread() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(output: "Ann <ann@x.io>\tLunch Friday\tWednesday, October 28, 2026 at 9:10:00 AM\tfalse\nBank\tStatement ready\tTuesday, October 27, 2026 at 8:00:00 AM\ttrue\n") }
        let tool = MailTool(gate: h.gate, script: AppleScript(process: h.process))
        #expect(try await tool.call(arguments: .init(action: .inbox)) == "[unread] Wednesday, October 28, 2026 at 9:10:00 AM | Ann <ann@x.io> | Lunch Friday\nTuesday, October 27, 2026 at 8:00:00 AM | Bank | Statement ready")
        #expect(try await tool.call(arguments: .init(action: .inbox, query: "bank")).contains("Statement ready"))
        #expect(try await tool.call(arguments: .init(action: .inbox, query: "zzz")).contains("No matching messages"))
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func automationDenialTellsTheUserWhatToEnable() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(status: 1, output: "execution error: Not authorized to send Apple events to Mail. (-1743)") }
        let tool = MailTool(gate: h.gate, script: AppleScript(process: h.process))
        let result = try await tool.call(arguments: .init(action: .inbox))
        #expect(result == "Rick is not allowed to control Mail. Enable it in System Settings > Privacy & Security > Automation, then try again.")
        h.process.reply { _ in ProcessResult(timedOut: true) }
        #expect(try await tool.call(arguments: .init(action: .inbox)).contains("did not answer in time"))
    }

    @Test func messagesNormalizeHandlesAndNeverGuessANameIntoANumber() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let tool = MessagesTool(gate: h.gate, script: AppleScript(process: h.process))
        #expect(try await tool.call(arguments: .init(to: "+1 (555) 123-4567", text: "On my way")) == "Sent to +15551234567.")
        #expect(try await tool.call(arguments: .init(to: "sam@icloud.com", text: "Hi")) == "Sent to sam@icloud.com.")
        #expect(try await tool.call(arguments: .init(to: "Mom", text: "Hi")).contains("Look up names with contacts"))
        #expect(try await tool.call(arguments: .init(to: "12", text: "Hi")).contains("phone number"))
        #expect(try await tool.call(arguments: .init(to: "+15551234567", text: " ")).contains("text"))
        #expect(h.presenter.asked.count == 2 && h.presenter.asked[0].summary.hasPrefix("Send message to +15551234567:\nOn my way") && h.presenter.asked[0].risk == .externalEffect)
        #expect(h.process.specs.map { Array($0.arguments.dropFirst(3)) } == [["+15551234567", "On my way"], ["sam@icloud.com", "Hi"]])
    }

    @Test func openingAppsScriptsAndInstallersIsHighRiskButDocumentsAreNot() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let tool = appsTool(h)
        for name in ["run.command", "Tool.app", "setup.pkg", "notes.txt"] { try Data("x".utf8).write(to: h.home.appending(path: name)) }
        let script = h.home.appending(path: "bare")
        try Data("#!/bin/sh\n".utf8).write(to: script)
        chmod(script.path, 0o755)
        for name in ["run.command", "Tool.app", "setup.pkg", "notes.txt"] { _ = try await tool.call(arguments: .init(action: .openURL, target: "~/" + name)) }
        #expect(h.presenter.asked.map(\.risk) == [.system, .system, .system, .reversibleWrite])
        h.presenter.decisions = [.allowOnce]
        _ = try await tool.call(arguments: .init(action: .openURL, target: "~/bare"))
        #expect(h.presenter.asked.last?.risk == .system)
    }

    @Test func shortcutNamesCannotBeOptions() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tool = ShortcutsTool(gate: h.gate, process: h.process, scratch: h.root)
        #expect(try await tool.call(arguments: .init(action: .run, name: "--output-path=/tmp/x")).contains("name"))
        #expect(h.presenter.asked.isEmpty && h.process.specs.isEmpty)
    }

    @Test func updatePlanShowsEachStepWithItsMarkAndNeverAsks() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tool = UpdatePlanTool(gate: h.gate)
        let plan = UpdatePlanArguments(plan: [PlanStep(step: "Read the file", status: .completed), PlanStep(step: "Edit it", status: .in_progress), PlanStep(step: "Save", status: .pending)])
        #expect(try await tool.call(arguments: plan) == "Plan updated:\n[x] Read the file\n[>] Edit it\n[ ] Save")
        #expect(h.presenter.asked.isEmpty && h.log.statuses == [.done])
    }

    @Test func updatePlanClipsLongStepsAndRejectsNoStepsOrTooMany() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tool = UpdatePlanTool(gate: h.gate)
        let long = try await tool.call(arguments: UpdatePlanArguments(plan: [PlanStep(step: String(repeating: "x", count: 500), status: .pending)]))
        #expect(long == "Plan updated:\n[ ] " + String(repeating: "x", count: UpdatePlanArguments.maxStepCharacters) + "…")
        let none = try await tool.call(arguments: UpdatePlanArguments(plan: []))
        let tooMany = try await tool.call(arguments: UpdatePlanArguments(plan: (0...UpdatePlanArguments.maxSteps).map { PlanStep(step: "Step \($0)", status: .pending) }))
        #expect(none.contains("Give 1 to 12 steps.") && tooMany.contains("Give 1 to 12 steps."))
        let limit = try await tool.call(arguments: UpdatePlanArguments(plan: (1...UpdatePlanArguments.maxSteps).map { PlanStep(step: "Step \($0)", status: .pending) }))
        #expect(limit.hasPrefix("Plan updated:") && limit.split(separator: "\n").count == 13)
        #expect(h.log.statuses == [.done, .failed, .failed, .done])
    }
}

@Test func capabilityLineIsStableAndTheClockIsSeparate() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
    let early = RickTools.nowLine(now: Date(timeIntervalSince1970: 1_793_000_000), calendar: calendar)
    let late = RickTools.nowLine(now: Date(timeIntervalSince1970: 1_793_000_060), calendar: calendar)
    #expect(!RickTools.capabilityLine.contains("Now:"))
    #expect(early.hasPrefix("Now: ") && early.hasSuffix("Europe/Berlin.") && early != late)
}
