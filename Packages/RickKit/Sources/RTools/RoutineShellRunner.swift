import Foundation
import RChat
import RHome
import RStore
import RToolsCore

/// Runs the `run:` steps of a routine file. The command is the exact text a person approved and never changes between runs; what does change reaches it only as stdin and environment.
public struct RoutineShellRunner: Sendable {
    let paths: FilePaths
    let process: any ProcessRunning
    let window: Int

    public static let maxSeconds = 300
    /// Variables a step cannot set, because they change which program or startup file the approved command ends up running.
    private static let reserved: Set<String> = ["PATH", "HOME", "SHELL", "ZDOTDIR", "IFS", "ENV", "BASH_ENV", "TMPDIR", "USER", "LOGNAME",
                                                  "PYTHONPATH", "PYTHONSTARTUP", "PYTHONHOME", "NODE_OPTIONS", "NODE_PATH", "RUBYOPT", "RUBYLIB", "PERL5OPT", "PERL5LIB", "GIT_SSH_COMMAND", "GIT_EXEC_PATH"]
    private static let reservedPrefixes = ["DYLD_", "LD_", "ZSH"]
    private static let stdinVariable = "RICK_STEP_STDIN"

    init(paths: FilePaths, process: any ProcessRunning, window: Int) { self.paths = paths; self.process = process; self.window = window }

    /// The folder a step runs in: home, or its `cwd`, which must exist.
    public func directory(_ cwd: String?) throws -> URL {
        let url = cwd.nonEmpty == nil ? paths.home : try paths.resolve(cwd)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else { throw ChatError.invalidRequest("Working folder not found: \(url.path)") }
        return url
    }

    /// The same checks the approval card was built from, so a command that was never approvable shows why before it is run.
    public func vet(_ command: String, cwd: String?) -> ShellVet { ShellTool.vet(command, directory: (try? directory(cwd)) ?? paths.home, paths: paths) }

    /// Throws unless this step may run now: not blocked, not above what was approved, and exactly the approved text of the approved file version. O(command).
    public func check(_ step: RoutineStep, pin: RoutineApproval, file: RoutineFile) throws -> (command: String, directory: URL) {
        guard case .run(let command, let cwd, _, _, _) = step.action else { throw ChatError.invalidRequest("Step \(step.id) is not a shell step.") }
        let vet = vet(command, cwd: cwd)
        if let why = vet.hardline { throw ChatError.declined("Blocked: Rick never does this (\(why)). Nothing was changed.") }
        if vet.refused != nil { throw ChatError.declined("Blocked: \(UIDriving.hint)") }
        if let why = vet.alwaysAsk { throw ChatError.declined("This command cannot be pre-approved: \(why). Nothing was changed.") }
        guard pin.fileHash == file.approvalHash, pin.commands.contains(command) else { throw ChatError.declined("This command was not approved in this version of the routine file. Nothing was changed.") }
        guard vet.risk <= pin.ceiling else { throw ChatError.declined("This command is riskier than what was approved. Nothing was changed.") }
        return (command, try directory(cwd))
    }

    /// `stdin` and `env` carry data. The command text is passed to the shell untouched; stdin is a private temporary file the shell reads from before the command starts. Output is cut to the step's `maxOutput`.
    public func run(_ step: RoutineStep, pin: RoutineApproval, file: RoutineFile, stdin: String?, env: [String: String]) async throws -> StepOutput {
        let (command, folder) = try check(step, pin: pin, file: file)
        guard case .run(_, _, _, _, let parseJSON) = step.action else { throw ChatError.invalidRequest("Step \(step.id) is not a shell step.") }
        var environment = ProcessInfo.processInfo.environment
        for (name, value) in env {
            guard name.first.map({ $0.isLetter || $0 == "_" }) == true, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }), !Self.reserved.contains(name), !Self.reservedPrefixes.contains(where: name.hasPrefix) else {
                throw ChatError.invalidRequest("The variable \(name) cannot be set by a step.")
            }
            environment[name] = value
        }
        var script = command
        var input: URL?
        defer { input.map { try? FileManager.default.removeItem(at: $0) } }
        if let stdin {
            let url = FileManager.default.temporaryDirectory.appending(path: "rick-step-" + UUID().uuidString)
            guard FileManager.default.createFile(atPath: url.path, contents: Data(stdin.utf8), attributes: [.posixPermissions: 0o600]) else { throw ChatError.invalidRequest("Rick could not prepare the step's input.") }
            input = url
            environment[Self.stdinVariable] = url.path
            script = "exec < \"$\(Self.stdinVariable)\"\n" + command
        }
        let seconds = min(max(step.timeout, 1), Self.maxSeconds)
        let limit = min(max(step.maxOutput, 200), window * 4)
        let result = try await process.run(ProcessSpec("/bin/zsh", ["-lc", script], directory: folder, environment: environment, timeout: .seconds(seconds), maxBytes: 4 * limit, tailBytes: 4 * limit))
        let text = (result.timedOut ? "Timed out after \(seconds)s and was killed.\n" : "") + ShellTool.windowed(result, characters: limit)
        var output = StepOutput(text: text, ok: result.status == 0 && !result.timedOut, exit: Int(result.status), truncated: ShellTool.cuts(result, characters: limit))
        guard parseJSON, output.ok else { return output }
        var whole: JSONValue?
        if result.droppedBytes == 0 { whole = try? JSONDecoder().decode(JSONValue.self, from: Data(result.output.utf8)) }
        if whole == nil { output.ok = false; output.text = "The output is not complete JSON.\n" + output.text }
        output.json = whole
        return output
    }
}
