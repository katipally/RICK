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

  rick chat [--agent claude|codex] [--session ID]
                                     talk to Rick, or to an agent that keeps its own session; approvals inline (--stream-json prints every event).
                                     Rick's chats are kept in the Notch's History; --session ID continues one, from either place
  rick run "prompt" | -              one task; prompt from the argument or stdin
  rick run --agent claude|codex "prompt"
                                     hand the task to Claude Code or Codex in --cwd FOLDER (default: here)
                                     The approvals it asks Rick for come to you like any other. Its own allow rules (~/.claude/settings.json,
                                     ~/.codex/rules) still apply and run without asking; Rick shows those steps as agent-policy.
                                     Codex also edits files in its working folder without asking (workspace-write sandbox).
  rick run --session ID "prompt"     continue that chat (the session= id a run prints, or one from rick sessions); with --agent, continue that task's Claude Code or Codex session in the folder it used
  rick agents                        whether Claude Code and Codex are installed and logged in
  rick resume [ID | --last]          continue a task; an agent task continues the agent's own session and is told to check what already ran
  rick sessions [list|show ID]       tasks from every surface, and the Notch's chats; show also prints a chat's messages
  rick sessions rm ID                remove a finished task and its events (a person at a terminal types y; the audit log keeps its rows)
  rick sessions export ID [--out FILE]
                                     save a task and its events as JSON, credential-looking lines replaced (default ./rick-session-ID.json)
  rick approvals                     approvals waiting for an answer
  rick approve [ID] [--allow|--deny] answer one (first answer wins). At a terminal it shows the whole card and you type y.
                                     A script can only deny, unless Settings has Allow scripts to answer approvals on.
  rick steer ID "message"            add a message to a running task of Rick's own (not --agent); it interrupts the step in progress, and "stop" alone stops the task
  rick stop ID | --all               stop one task for good, or every running, queued and waiting task; none resumes later (routines keep their schedules)
  rick tools [list | call NAME JSON] list tools, or run one through the approval gate; reads of Calendar, Reminders,
                                     Contacts, Mail, Messages and files outside your workspace ask first
  rick skills [list|show NAME|install PATH|rm NAME]
  rick routes [list|rm ID]           routes Rick learned from its own verified runs; remove one to forget it
  rick audit [-n COUNT]              what Rick did and who allowed it
  rick undo ID                       reverse a change
  rick doctor                        what works right now
  rick nm-host                       the link Rick's browser extension starts; a browser runs it, not a person
  rick app list                      the installed app CLIs; rick app APP --help shows one app's commands
  rick app APP COMMAND [--option value ...] [--json]
                                     run an app command through Rick (its approvals apply). Nonzero exit when the command fails
  rick app start|stop|status         the engine host (stop quits it; running tasks resume at the next start); login on|off|status starts it at login
  rick routines [list]               everything scheduled: routines, reminders, timers and follow-ups, each with its next time and last result
  rick routines add NAME [PROMPT] --every 30m | --at 08:00 [--days weekdays|mon,wed] | --once 2026-12-24T09:00
                                     writes ~/.rick/routines/NAME.md, the routine's file (a reminder with --remind is not a file)
                                     [--remind]: a reminder that shows a notice instead of running PROMPT, which is then an optional note
                                     [--zone Europe/Berlin] [--missed run|skip]
                                     [--watch FILE | --when calendar-changes [--ahead HOURS] | --when mail-changes|messages-changes [--query WORDS]
                                     | --when task-finished]: the model runs only when the check finds a change; a quiet tick costs no tokens
                                     Adding or switching on a routine shows a card with all of it in Rick; a person allows it there.
  rick routines show ID              a routine's file: its path, then its text
  rick routines path                 the folder of routine files, ~/.rick/routines
  rick routines validate PATH        check a routine file without Rick: exit 0 when it is valid, 1 with each problem and its line
  rick routines reload               read the folder again now (Rick also watches it)
  rick routines approve ID           approve the exact shell steps and allow list of a routine's file; a card shows them first
  rick routines on|off|rm|run|runs ID
                                     rm moves a routine's file to ~/.rick/routines/.trash
  rick waits [list | cancel ID]      tasks paused until a file, page or process changes
  rick logs [-n COUNT] [--follow]
  rick extract FILE [--limit BYTES]  a file's text as one JSON line; what Rick's file search runs for PDF and rich text files
  rick stay-awake on [--for 2h] | off | status
                                     keep the Mac from idle sleep (default 8h, never longer than 24h)
  rick mcp list
  rick mcp add NAME COMMAND [ARGS...] | NAME https://URL [--protocol 2025-11-25|2026-07-28]
                                     [--client-id ID [--client-secret keychain:NAME]] for a service that issued you an OAuth client
                                     a card shows the exact command; nothing runs until a person allows it (put -- before --options of the command)
  rick mcp rm NAME                   a card asks first
  rick mcp test NAME                 connect and list the server's tools; never calls one
  rick mcp serve                     Rick's tools as an MCP server on stdin and stdout, behind the same approvals

Options: --json (one result object), --stream-json (every event as a line), --no-wait (exit 5 instead of waiting
for an approval), --unattended (deny whatever needs an approval, exit 5; standing always-allow rules do not apply), --budget turns=N,tools=N,tokens=N,time=5m
(lower this task's limits), --model apple|pcc|PROVIDER[:ID], PROVIDER being anthropic, google, openai, minimax, openrouter or custom (use that model for this run only; consent and keys
still apply, so an unconsented provider fails the run and never falls back), --no-launch, -n COUNT.
Exit codes: 0 done, 1 failed, 2 usage, 3 engine not reachable, 4 denied, 5 needs approval (--no-wait, or --unattended hit one), 6 budget used,
7 stopped, 8 model unavailable or failed, 9 timeout, 10 needs the user's answer (ask_user, or a reply ending STATUS: NEEDS_USER), 130 Ctrl-C. With --json a failure adds error: {kind, message, action}.
Routines run unattended: whatever needs an approval is denied.
"""
