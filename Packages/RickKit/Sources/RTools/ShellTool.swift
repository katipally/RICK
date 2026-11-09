import Foundation
import FoundationModels
import RChat
import RHome

@Generable public struct ShellArguments: Sendable {
    @Guide(description: "zsh command line") public var command: String
    @Guide(description: "Working folder, default home") public var directory: String?
    @Guide(description: "Seconds before it is killed, default 30, max 300") public var timeout: Int?
}

public struct ShellTool: Tool {
    public let name = "shell"
    public let description = "Run a zsh command. Not for app UI (use computer) or plain file ops (use files). Always asks first. Output is truncated."
    let gate: ToolGate
    let paths: FilePaths
    let process: any ProcessRunning
    /// Whether to confine the command, read per call so a change in Settings applies at once.
    var sandbox: @Sendable () async -> Bool = { false }
    var scratch = FileManager.default.temporaryDirectory
    static let reviewableCharacters = 2000
    static let reviewableLines = 30

    public func call(arguments a: ShellArguments) async throws -> String {
        let confined = await sandbox()
        let planned = Result { try self.prepare(a) }
        return try await gate.run(name, "run", a.command, ask: {
            let plan = try planned.get()
            let sandboxLine = confined ? " Sandbox on: writes only in this folder and temp folders, \(plan.verdict.network ? "network allowed" : "no network")." : ""
            return Ask("Run in \(plan.directory.path). Risk: \(plan.verdict.line)\(sandboxLine)\n\(Self.visible(a.command))", plan.verdict.risk, destinations: Sentinel.destinations(inShell: a.command))
        }) {
            let plan = try planned.get()
            let seconds = min(max(a.timeout ?? 30, 1), 300)
            let shell = ["-lc", a.command]
            let (program, arguments) = confined ? sandboxed(shell, plan) : ("/bin/zsh", shell)
            let result = try await process.run(ProcessSpec(program, arguments, directory: plan.directory, timeout: .seconds(seconds), maxBytes: 4 * gate.window))
            let shown = String(result.output.prefix(gate.window))
            let omitted = result.droppedBytes + max(result.output.utf8.count - shown.utf8.count, 0)
            return (result.timedOut ? "Timed out after \(seconds)s and was killed.\n" : "exit \(result.status)\n") + shown
                + (omitted > 0 ? "\n[output truncated: \(omitted) more bytes. Narrow it with grep, head or tail]" : "")
        }
    }

    private struct Plan { var directory: URL; var verdict: ShellVerdict }

    private func sandboxed(_ shell: [String], _ plan: Plan) -> (String, [String]) {
        let home = paths.home
        let denied = FilePaths.secretFolders.map { home.appending(path: $0) } + paths.protected + [home.appending(path: "Library/LaunchAgents")]
        return ShellSandbox(writable: [plan.directory, scratch, URL(fileURLWithPath: "/private/tmp")], denied: denied).wrap("/bin/zsh", shell, network: plan.verdict.network)
    }

    /// Shows characters that draw nothing, such as zero-width and right-to-left controls, as `\u{...}`, so the card cannot disguise what runs.
    static func visible(_ command: String) -> String {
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
            throw ChatError.invalidRequest("Command is too long for the user to review (max \(Self.reviewableCharacters) characters, \(Self.reviewableLines) lines). Split it up.")
        }
        let url = a.directory.nonEmpty == nil ? paths.home : try paths.resolve(a.directory)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw ChatError.invalidRequest("Working folder not found: \(url.path)")
        }
        return url
    }
}
