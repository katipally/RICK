import Foundation
import RChat
import RStore
import RTools

/// Decides whether a routine file may run its shell steps and its `allow` list. They run only for the version of the steps and allow list a person approved, found by `RoutineFile.approvalHash`.
/// Editing the prompt, schedule, notify policy or name keeps an approval. Nothing here runs a command, and an approval is never turned into a grant for anything but this routine.
enum RoutineGate {
    enum Standing: Equatable {
        /// No shell step and no allow list.
        case notNeeded
        case approved
        /// The steps or allow list are new or changed since the last approval.
        case pending
    }

    struct Review: Equatable {
        /// The card: every command exactly as it will run, where, how risky, and what is allowed.
        var card: String
        /// The most any approvable command risks. A command classified above it later does not run.
        var ceiling: Risk
        /// False when every command can never run and nothing is allowed, so a card would ask for nothing.
        var approvable: Bool
        /// Why each command that can never run, and was left off the approval, never will.
        var never: [String]
    }

    static func standing(of file: RoutineFile, approval: RoutineApproval?) -> Standing {
        guard file.hasShell || !file.allow.isEmpty else { return .notNeeded }
        guard let approval, approval.fileHash == file.approvalHash, approval.commands == file.shellCommands, Set(approval.allow) == Set(file.allow) else { return .pending }
        return .approved
    }

    /// Vets every shell command as the runner will and lists them with the allow list. A command Rick never runs, or one that always asks, is shown as such and is never pinned. O(commands x command length).
    static func review(_ file: RoutineFile, name: String, path: String, runner: RoutineShellRunner?) -> Review {
        var lines: [String] = [], never: [String] = [], ceiling = Risk.read, approvable = !file.allow.isEmpty
        for case .run(let command, let cwd, _, _, _) in file.steps.map(\.action) {
            let number = lines.count + 1
            var line = "\(number). " + ShellTool.visible(command) + "\n   Folder: " + (cwd ?? "~")
            if let vet = runner?.vet(command, cwd: cwd) {
                if let why = vet.hardline { never.append("Rick never runs step \(number) (\(why))"); line += "\n   Never runs: Rick never does this (\(why))." }
                else if vet.refused != nil { never.append("Step \(number) drives the screen"); line += "\n   Never runs: use the driver tools for this." }
                else if let why = vet.alwaysAsk { never.append("Step \(number) cannot be pre-approved (\(why))"); line += "\n   Never runs without asking: \(why)." }
                else { line += "\n   Risk: " + vet.line; ceiling = max(ceiling, vet.risk); approvable = true }
            }
            lines.append(line)
        }
        var card = "Approve the routine file \"\(name)\"?\n~/.rick/\(path), steps and allowances version \(file.approvalHash.prefix(8))\n"
        if !lines.isEmpty { card += "\nShell commands, exactly as they will run:\n" + lines.joined(separator: "\n") + "\n" }
        if !file.allow.isEmpty { card += "\nAllowed without asking: " + file.allow.joined(separator: ", ") + "\n" }
        card += "\nThese run on every run with no further asking, until the steps or the allowed list change. Any such edit, by you or by Rick, asks again."
        return Review(card: card, ceiling: ceiling, approvable: approvable, never: never)
    }
}
