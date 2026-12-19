import Foundation
import FoundationModels
import RChat
import RComputer
import RHome
import RToolsCore

@Generable public struct ShellArguments: Sendable {
    @Guide(description: "zsh command line") public var command: String
    @Guide(description: "Working folder, default home") public var directory: String?
    @Guide(description: "Seconds before it is killed, default 30, max 300") public var timeout: Int?
}

/// What a shell line is before it runs: why it can never run, what it risks, and whether it asks even on Auto.
public struct ShellVet: Sendable, Equatable {
    /// Why Rick never runs it, whatever anyone approves.
    public var hardline: String?
    /// Set for a line that drives the screen, which only the driver tools may do.
    public var refused: String?
    public var risk: Risk
    /// Why it asks every time and can never be approved ahead of time: a payment, a bulk delete outside the workspace, quitting an app with unsaved work.
    public var alwaysAsk: String?
    public var line: String
}

public struct ShellTool: Tool, ReadOnlyCall {
    public let name = "shell"
    public let description = "Run a zsh command when its output is needed. Not for app UI (use the driver tools) or file ops (use files). A refusal is final; never rephrase around it. Output is truncated. osascript: name its app, only read (documents go through the driver tools), 10 s limit."
    let gate: ToolGate
    let paths: FilePaths
    let process: any ProcessRunning
    var unsavedWindows: @Sendable (String) -> Int = UnsavedWork.openEdits(matching:)
    var granted: @Sendable (String) -> Bool = AutomationConsent.isGranted
    var bundleID: @Sendable (String) -> String? = AutomationConsent.bundleID(named:)
    static let reviewableCharacters = 6000
    static let reviewableLines = 80

    /// The command the classifier would run without asking.
    public func isReadOnly(_ a: ShellArguments) -> Bool { (try? prepare(a))?.verdict.worst == .readOnly }

    public func call(arguments a: ShellArguments) async throws -> String {
        if UIDriving.shell(a.command) { return AutomationTool.reply(.refused, UIDriving.marker, hint: UIDriving.hint) }
        if let app = UIDriving.documents(inShell: a.command) { return AutomationTool.reply(.refused, UIDriving.marker, hint: UIDriving.documentHint(app)) }
        let planned = Result { try self.prepare(a) }
        return try await gate.run(name, "run", a.command, ask: {
            let plan = try planned.get()
            guard plan.verdict.worst != .readOnly else { return nil }
            return Ask("Run in \(plan.directory.path). Risk: \(plan.verdict.line)\n\(Self.visible(a.command))", plan.verdict.risk, destinations: Sentinel.destinations(inShell: a.command), alwaysAsk: plan.verdict.alwaysAsk ?? (plan.verdict.quitTargets.contains { unsavedWindows($0) > 0 } ? "Quits an app with unsaved changes" : nil))
        }) {
            let plan = try planned.get()
            let scripted = a.command.contains("osascript")
            let seconds = min(max(a.timeout ?? 30, 1), scripted ? AutomationTool.appleEventSeconds : 300)
            let found = AutomationConsent.targets(inShell: a.command, directory: plan.directory, bundleID: bundleID)
            if found.uncertain { return AutomationTool.reply(.refused, hint: "osascript here does not name an app Rick can check, so it is not run. Use the automation tool with the app's bundle id, or the driver tools.") }
            if let off = found.apps.first(where: { !granted($0.id) }) { return AutomationConsent.notGrantedReply(off.name, bundleID: off.id) }
            let spec = ProcessSpec("/bin/zsh", ["-lc", a.command], directory: plan.directory, timeout: .seconds(seconds), maxBytes: 4 * gate.window, tailBytes: 4 * gate.window, grace: scripted ? AutomationTool.killGrace : .zero)
            let mode = await gate.approver.shellSandbox(taskID: gate.taskID, caller: gate.caller)
            var result = try await process.run(try sandboxed(spec, mode))
            var blockedNote = ""
            if ShellSandbox.blocked(result.output + result.tail, status: result.status, mode: mode), !result.timedOut {
                if let outside = try await askOutside(a.command, in: plan.directory, mode: mode) {
                    result = try await process.run(spec)
                    await gate.approver.finish(outside, error: nil, undo: "none")
                } else {
                    blockedNote = "\n[The shell sandbox (\(mode.rawValue)) may have blocked this, and running it outside the sandbox was not allowed. It limits writes to the working folder, folders the user named, temp and dev caches\(mode == .strict ? ", and the network to this Mac" : ""). Do not look for a way around it; tell the user what was blocked.]"
                }
            }
            if scripted && result.timedOut { return AutomationTool.unanswered(found.apps.first?.name ?? "The app", seconds: seconds) }
            let window = gate.window
            let saved = Self.cuts(result, characters: window) ? gate.results.spill?.save(Self.whole(result)) : nil
            let output = Self.windowed(result, characters: saved.map { max(window - $0.count - 1, 200) } ?? window) + (saved.map { "\n" + $0 } ?? "") + blockedNote
            return (result.timedOut ? "Timed out after \(seconds)s and was killed.\n" : "exit \(result.status)\n") + output
        }
    }

    /// The checks `call` makes before it asks, for a caller that approves ahead of time. O(command).
    package static func vet(_ command: String, directory: URL, paths: FilePaths) -> ShellVet {
        let verdict = ShellClassifier(paths: paths, directory: directory).classify(command)
        let drives = UIDriving.shell(command) || UIDriving.documents(inShell: command) != nil
        let unsaved = verdict.quitTargets.contains { UnsavedWork.openEdits(matching: $0) > 0 } ? "Quits an app with unsaved changes" : nil
        return ShellVet(hardline: Hardline.violation(tool: "shell", text: command), refused: drives ? UIDriving.marker : nil, risk: verdict.risk, alwaysAsk: verdict.alwaysAsk ?? unsaved, line: verdict.line)
    }

    /// `spec` run inside the sandbox of `mode`: the same shell, started by `sandbox-exec`, so every child inherits the limits. Fails closed when the sandbox cannot start.
    private func sandboxed(_ spec: ProcessSpec, _ mode: ShellSandboxMode) throws -> ProcessSpec {
        guard mode != .off else { return spec }
        guard FileManager.default.isExecutableFile(atPath: ShellSandbox.executable) else {
            throw ChatError.invalidRequest("The shell sandbox is not available on this Mac, so nothing was run. The user can turn it off in Settings > Privacy > Shell sandbox.")
        }
        let home = FilePaths.canonical(paths.home).path
        let rick = paths.protected.map { FilePaths.canonical($0).path }
        let hidden = (FilePaths.secretFolders + ShellSandbox.hiddenInHome).map { home + "/" + $0 } + rick.flatMap { root in ShellSandbox.hiddenInRick.map { root + "/" + $0 } }
        let profile = ShellSandbox.profile(mode, directory: FilePaths.canonical(spec.directory ?? paths.home).path, grants: grants().map { FilePaths.canonical($0).path }, hidden: hidden, home: home, temporary: Self.temporary)
        var run = spec
        run.arguments = ["-p", profile, spec.executable] + spec.arguments
        run.executable = ShellSandbox.executable
        run.environment = ProcessInfo.processInfo.environment.merging(["RICK_SANDBOX": mode.rawValue]) { $1 }
        return run
    }

    /// Where a command may write beyond its working folder: `~/Rick`, the agent's folder, where large results are saved, and each folder or file the user wrote out in this turn. O(words in the message).
    private func grants() -> [URL] {
        let written = paths.userWords.matches(of: /(?:~|\/)[^\s'"<>|;&()]+/).compactMap { try? paths.resolve(String($0.output).trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!?"))) }
        return [paths.workFolder] + (paths.agentFolder.map { [$0] } ?? []) + paths.readable + written.filter { FileManager.default.fileExists(atPath: $0.path) && paths.inWorkspace($0) }
    }

    /// Temp folders, which every tool needs: `/tmp` and this user's temp and cache folders under `/var/folders`.
    private static let temporary: [String] = (["/tmp", "/var/tmp", NSTemporaryDirectory(), darwinFolder(_CS_DARWIN_USER_CACHE_DIR)].compactMap { $0 }).map { FilePaths.canonical(URL(fileURLWithPath: $0)).path }

    private static func darwinFolder(_ name: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        return confstr(name, &buffer, buffer.count) > 0 ? String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : nil
    }

    /// The card to run `command` again outside the sandbox, which `authorize` never answers by itself: it asks on Auto, ignores "always allow" and a session pass, and an unattended run declines it.
    /// Nil when it was not allowed.
    private func askOutside(_ command: String, in directory: URL, mode: ShellSandboxMode) async throws -> Authorization? {
        let summary = "Run outside the sandbox in \(directory.path)? It stopped this command, which may already have done part of its work. Risk: Runs with your full access to your files and network.\n\(Self.visible(command))"
        do { return try await gate.approver.authorize(ApprovalRequest(tool: "shell", action: "unsandboxed", summary: summary, risk: .system, alwaysAsk: true, taskID: gate.taskID, caller: gate.caller)) }
        catch is CancellationError { throw CancellationError() }
        catch { return nil }
    }

    /// Where the head ends in a window: a build prints its cause first and its verdict last, so the tail gets the larger share.
    static let headShare = 0.4

    static func cuts(_ result: ProcessResult, characters: Int) -> Bool { result.droppedBytes > 0 || result.output.count > characters }

    /// Everything the run kept: its head, and its tail when the middle was dropped. A tail that overlaps the head adds only the bytes after it.
    static func whole(_ result: ProcessResult) -> String {
        guard result.droppedBytes > 0 else { return result.output }
        let kept = result.tail.utf8.count
        return result.droppedBytes <= kept ? result.output + String(decoding: result.tail.utf8.suffix(result.droppedBytes), as: UTF8.self)
            : result.output + "\n[... \(result.droppedBytes - kept) bytes not kept ...]\n" + result.tail
    }

    /// The output within `characters`: all of it when it fits, else its head and its end around a count of what lies between.
    static func windowed(_ result: ProcessResult, characters: Int) -> String {
        guard cuts(result, characters: characters) else { return result.output }
        let head = String(result.output.prefix(Int(Double(characters) * headShare)))
        let tail = String((result.tail.isEmpty ? result.output : result.tail).suffix(characters - head.count))
        let omitted = result.output.utf8.count + result.droppedBytes - head.utf8.count - tail.utf8.count
        return head + "\n[... \(max(omitted, 0)) bytes omitted. Narrow it with grep, head or tail ...]\n" + tail
    }

    private struct Plan { var directory: URL; var verdict: ShellVerdict }

    /// Shows characters that draw nothing, such as zero-width and right-to-left controls, as `\u{...}`, so the card cannot disguise what runs.
    public static func visible(_ command: String) -> String {
        command.unicodeScalars.reduce(into: "") { text, scalar in
            let hidden = scalar != "\n" && scalar != "\t" && [.control, .format, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory)
            text += hidden ? "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}" : String(scalar)
        }
    }

    private func prepare(_ a: ShellArguments) throws -> Plan {
        let directory = try folder(a)
        return Plan(directory: directory, verdict: ShellClassifier(paths: paths, directory: directory).classify(a.command))
    }

    private func folder(_ a: ShellArguments) throws -> URL {
        guard a.command.nonEmpty != nil else { throw ChatError.invalidRequest("Provide command.") }
        guard a.command.count <= Self.reviewableCharacters, a.command.split(separator: "\n", omittingEmptySubsequences: false).count <= Self.reviewableLines else {
            throw ChatError.invalidRequest("Command is too long for the user to review (max \(Self.reviewableCharacters) characters, \(Self.reviewableLines) lines). Write long text to a file with files write, then run a short command on it.")
        }
        let url = a.directory.nonEmpty == nil ? paths.home : try paths.resolve(a.directory)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw ChatError.invalidRequest("Working folder not found: \(url.path)")
        }
        return url
    }
}
