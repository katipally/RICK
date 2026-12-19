# Command line

The `rick` command is inside the app (`Contents/Helpers/rick`) and talks to the running Rick. Nothing is installed until you say yes in setup or Settings → General → Startup (`command_line_tool`). Then Rick links it into `~/.local/bin` (a real file named `rick` there is left alone), and because that folder is not on a stock macOS `PATH`, runs a login `zsh` once and, when it does not find the folder, appends one block to `~/.zprofile` (or `$ZDOTDIR/.zprofile`), marked `# rick cli`, once; no other line is touched. Later launches only repair the link, with no shell. Turning it off removes the link and the marked lines and nothing else. Start at login is likewise registered only on your yes; a launch only moves it with the app. Any `rick` command starts Rick if it is not running and waits up to 20 seconds for it; `--no-launch` prevents that. `rick app login on|off|status` and `rick doctor` report and change start at login.

`rick mcp serve` runs Rick's tools as an MCP server on stdin and stdout, and starts Rick the same way when it is down. It publishes the tools a Rick turn is built with, through the same approvals (reads ask too) and without skills you turned off: files, shell, web, calendar, reminders, contacts, clipboard, notify, apps, shortcuts, system, mail, messages, browse, memory, plus generate_image when image output is on and read_skill when a skill is on. Tools that need the screen, a chat, a task or a model are not published: schedule, the driver's app tools, desktop_worker, task, ask_user, wait_until, update_plan, card, board and find. Point an MCP host at it by hand, for example `claude mcp add rick -- rick mcp serve`. Rick does not write into other apps' configuration. Anything that changes something still asks you in Rick first.

## Reference

`rick --help` prints this text:

```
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
  rick stop ID | --all               stop one task for good, or every running, queued and waiting task; none resumes later (reminders and watches keep their schedules)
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
```
