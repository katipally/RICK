import Foundation
import FoundationModels
import RChat
import RSandbox

@Generable public enum SandboxAction: String, Sendable { case status, start, exec, screenshot, stop }

@Generable public struct SandboxArguments: Sendable {
    public var action: SandboxAction
    @Guide(description: "exec: the shell command to run inside the VM") public var command: String?
    @Guide(description: "exec: seconds to wait, 1 to 600. Default 60") public var timeoutSeconds: Int?
    @Guide(description: "stop: keep the VM instead of deleting it") public var keep: Bool?
}

/// A throwaway macOS VM for risky, long or parallel work. Whatever runs inside never touches the user's Mac, accounts or files.
public struct SandboxTool: Tool {
    public static let maxSeconds = 600
    public let name = "sandbox"
    public let description = "Run work in a throwaway macOS VM instead of on the user's Mac: status, start one, exec a shell command in it, screenshot it, stop it. After start, control its apps with its MCP server."
    let gate: ToolGate
    let manager: SandboxManager
    let process: any ProcessRunning

    public init(gate: ToolGate, manager: SandboxManager, process: any ProcessRunning) {
        self.gate = gate; self.manager = manager; self.process = process
    }

    private var owner: String { gate.taskID ?? "chat" }

    public func call(arguments a: SandboxArguments) async throws -> String {
        try await gate.run(name, a.action.rawValue, Page.clip(a.command ?? "", 60), ask: {
            switch a.action {
            case .status, .screenshot: nil
            case .stop: gate.readOnly ? Ask("Stop the sandbox VM", .reversibleWrite) : nil
            case .start: Ask("Start a sandbox VM. It uses memory and disk on this Mac until it is stopped.", .reversibleWrite)
            case .exec: Ask("Run in the sandbox VM, not on this Mac:\n" + Page.clip(a.command ?? "", 400), .system)
            }
        }) {
            switch a.action {
            case .status:
                return await manager.status().summary + (await manager.current(for: owner).map { "\nThis task holds \($0.name)." } ?? "")
            case .start:
                guard await manager.status().image == .ready else {
                    await manager.prepare()
                    return "The sandbox is not ready yet: lume is starting or the base image is downloading. Check sandbox status, and start again when the image is ready."
                }
                let vm = try await manager.acquire(for: owner)
                return vm.guidance
            case .exec:
                guard let command = a.command.nonEmpty else { throw ChatError.invalidRequest("Provide command.") }
                guard let vm = await manager.current(for: owner) else { throw ChatError.invalidRequest("No sandbox VM for this task. Call sandbox start first.") }
                let seconds = min(max(a.timeoutSeconds ?? 60, 1), Self.maxSeconds)
                let run = try manager.shellInvocation(vm, command: command, timeoutSeconds: seconds)
                let result = try await process.run(ProcessSpec(run.executable, run.arguments, timeout: .seconds(seconds + 10), maxBytes: 32 * 1024))
                let dropped = result.droppedBytes > 0 ? "\n[\(result.droppedBytes) more bytes dropped]" : ""
                return (result.timedOut ? "Timed out after \(seconds) seconds.\n" : "Exit \(result.status).\n") + result.output + dropped
            case .screenshot:
                guard let vm = await manager.current(for: owner) else { throw ChatError.invalidRequest("No sandbox VM for this task. Call sandbox start first.") }
                return "Saved the VM's screen to \(try await manager.screenshot(of: vm).path)."
            case .stop:
                guard let vm = await manager.current(for: owner) else { return "No sandbox VM for this task." }
                await manager.release(vm, keep: a.keep)
                return a.keep == true ? "Stopped \(vm.name) and kept it." : "Stopped and deleted \(vm.name)."
            }
        }
    }
}
