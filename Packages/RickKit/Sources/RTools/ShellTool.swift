import Foundation
import FoundationModels
import RChat

@Generable public struct ShellArguments: Sendable {
    @Guide(description: "zsh command line") public var command: String
    @Guide(description: "Working folder, default home") public var directory: String?
    @Guide(description: "Seconds before it is killed, default 30, max 300") public var timeout: Int?
}

public struct ShellTool: Tool {
    public let name = "shell"
    public let description = "Run a zsh command on this Mac. Always asks the user first. Output is truncated."
    let gate: ToolGate
    let paths: FilePaths
    let process: any ProcessRunning

    public func call(arguments a: ShellArguments) async throws -> String {
        try await gate.run(name, "run", a.command, ask: {
            ("Run in \(try folder(a).path):\n\(a.command)", .high)
        }) {
            let seconds = min(max(a.timeout ?? 30, 1), 300)
            let result = try await process.run(ProcessSpec("/bin/zsh", ["-lc", a.command], directory: try folder(a), timeout: .seconds(seconds), maxBytes: 4 * Page.characters))
            let shown = String(result.output.prefix(Page.characters))
            let omitted = result.droppedBytes + max(result.output.utf8.count - shown.utf8.count, 0)
            return (result.timedOut ? "Timed out after \(seconds)s and was killed.\n" : "exit \(result.status)\n") + shown
                + (omitted > 0 ? "\n[output truncated: \(omitted) more bytes. Narrow it with grep, head or tail]" : "")
        }
    }

    private func folder(_ a: ShellArguments) throws -> URL {
        guard a.command.nonEmpty != nil else { throw ChatError.invalidRequest("Provide command.") }
        let url = a.directory.nonEmpty == nil ? paths.home : try paths.resolve(a.directory)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw ChatError.invalidRequest("Working folder not found: \(url.path)")
        }
        return url
    }
}
