import Foundation
import os
import RChat
import REngine
import RHome

public enum RickCLI {
    /// Runs one command line (without the program name) and returns the exit code. Ctrl-C stops what is running cleanly and returns 130.
    public static func main(_ arguments: [String], env: CLIEnvironment) async -> Int32 {
        let interrupted = OSAllocatedUnfairLock(initialState: false)
        let work = Task { var commands = Commands(env: env); return await commands.dispatch(arguments) }
        let watcher = Task { for await _ in env.interrupts { interrupted.withLock { $0 = true }; work.cancel(); return } }
        let code = await work.value
        watcher.cancel()
        return interrupted.withLock { $0 } ? Exit.interrupted.rawValue : code.rawValue
    }
}

struct Failure: Error {
    let exit: Exit
    let message: String
}

let helpText = """
rick: the command line for Rick. Rick.app runs the work; this talks to it.

  rick chat                          talk to Rick; approvals inline (--stream-json prints every event)
  rick run "prompt" | -              one task; prompt from the argument or stdin
  rick run --agent claude|codex "prompt"
                                     hand the task to Claude Code or Codex in --cwd FOLDER (default: here)
                                     Its approvals come to you like any other. Rick never lets it skip them.
  rick agents                        whether Claude Code and Codex are installed and logged in
  rick resume [ID | --last]          continue a task
  rick sessions [list|show ID]       tasks from every surface
  rick approvals                     approvals waiting for an answer
  rick approve [ID] --allow|--deny   answer one (first answer wins)
  rick tools [list | call NAME JSON] list tools, or run one through the approval gate
  rick skills [list|show NAME|install PATH|rm NAME]
  rick audit [-n COUNT]              what Rick did and who allowed it
  rick undo ID                       reverse a change
  rick doctor                        what works right now
  rick app start|stop|status         the engine host; login on|off|status starts it at login
  rick logs [-n COUNT] [--follow]
  rick mcp list
  rick mcp serve                     Rick's tools as an MCP server on stdin and stdout, behind the same approvals

Options: --json (one result object), --stream-json (every event as a line), --no-wait (exit 5 instead of waiting
for an approval), --unattended (deny whatever is not already allowed), --budget turns=N,tools=N,tokens=N,time=5m
(lower this task's limits), --model auto|local|pcc|anthropic[:ID]|google[:ID] (pick the route; consent and keys
still apply, so an unconsented provider falls back with a notice), --no-launch, -n COUNT.
Exit codes: 0 done, 1 failed, 2 usage, 3 engine not reachable, 4 denied, 5 needs approval, 6 budget used,
7 stopped, 8 model unavailable, 9 timeout, 130 Ctrl-C.
Not available yet: routines, waits, stay-awake, pair, mcp add|rm|test.
"""
