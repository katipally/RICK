# Delegate mode

Written 2026-11-06 for macOS 27.

Hand Rick a task and carry on. Rick works in the background and interrupts only for a decision or when it is done. The person can look in, take the controls, or stop it at any time.

```
 chat: task start ---> Engine ---> background turn (TurnRunner / TurnLoop)
                          |               |
                          |               +--> tools --> ToolGate --> Approver (approvals, Sentinel)
                          |               +--> TaskControl.checkpoint  (pause point between calls)
                          v
                     TaskStore (records + events)          Approver.pending
                          |                                       |
                          +-------------> DelegateInbox <---------+
                                               |
              +--------------+-----------------+----------------+
              |              |                 |                |
        Chats > Tasks     TaskNotifier    TaskDetailView    Take over / Hand back
        Needs you         decisions and   plan, timeline,   (TaskControl)
        Running / Done    completion      live view
```

## Principles

- **Interrupt for decisions and the end, nothing else.** Progress stays in the inbox.
- **The person can always take over.** A hold is cooperative, so no half-finished click is ever cut.
- **Outbound is guarded where nobody watches.** Sentinel asks about new websites in background work only, unless the person widens it.
- **Nothing recorded without a stop.** A demo lives in memory until the person saves a skill, and Stop Everything discards it.
- **Adaptive.** Every size follows content and the window. Zero tasks, fifty tasks, long goals and a closed window each have a defined state.

## Inbox

`DelegateInbox` (App/Chat) follows the task store every 3 seconds while the tab is visible, and the approver and `TaskControl` live. Per task it reads new events only (a cursor per task), keeping the plan from the last `update_plan` result.

```
 Needs you   pending approvals (Approve / Deny / Allow this domain), questions (options + free answer)
 Running     queued, running, needsApproval, paused           (status line, plan bar, elapsed, Take over, Stop)
 Waiting     parked on a wait or a follow-up                  (who it waits on, next check time)
 Done        completed, failed, cancelled, needs review        (Resume with fresh observation)
```

- Status line order: hold, approval, question, tool in use plus progress, then how it ended.
- Approve stays off for half a second on a high-stakes card, as on every other surface. Inline cards never offer "Always allow" except for a Sentinel domain.
- Resume: a background task goes to the engine (`TaskDelegating.resume`, the `resume` op); a worker checkpoint goes through the chat as before.

## Open loops

Rick keeps its own list of work that is not finished, so a thread that spans days does not drop things. A turn carries it as a block headed "In flight" (marked as data, not instructions).

```
 In flight #hash:
 3f2a9c1d [waiting: Sam; next check Tue 9:00 AM] Reply from Sam | done when Sam confirms the date
 8b01d7e4 [working] Export the report | now building the PDF
 c4410aa2 [done, verified] Book the table: confirmed by email
```

- **What is on it.** Up to 40 open items, then the ones that ended in the last 3 days (up to 8). Order: needs you, a check that is due, waiting, then working. Lines shrink to a title and state to fit, then become "+N more, use task list". The block is at most 3,000 characters and scales down with a small model window.
- **`task` ops.** `track` puts the current task on the list with a name, a done-when and an optional "waiting on". Tracking again with the same `key` updates that item instead of adding one. `update` changes what is going on now or who it waits on. `finish` closes it as `done` or `cancelled`.
- **Evidence.** `finish` as done is refused without `evidence`, what Rick saw that shows it is true. Without evidence, Rick cancels the item or keeps it open. A done item with evidence reads "verified"; otherwise "unverified". Finishing also ends its waits and follow-ups.
- **Next check.** A follow-up or a `wait_until` sets when Rick looks again, and that time shows as "next check" on the list and in the inbox. The `track` result tells Rick to set one.
- **Waiting section.** The Tasks inbox lists tasks parked on a wait in **Waiting**, with "Waiting on ..." and the next check time. A parked task continues by itself when its wait ends.
- **Cap.** At most 50 open tracked items. Tracking a 51st fails with "The in-flight list already holds 50 open items. Finish or cancel one first."

## Notifications

`TaskNotifier` posts for background tasks only, and never while the notch shows the task.

```
 approval   category task.approval   Approve / Deny / Open   (low-risk, ask-once only; the rest Open)
 question   category task.question   Reply / Open
 finished   category task          Open   (finished, failed, stopped at its limit)
```

Permission is asked when the first background task starts (`BackgroundTasks.onStarted`). Approvals are time sensitive; Focus decides what shows. A banner response is judged again against the live approval, so a stale or forged one does nothing. Sentinel questions are ordinary approvals, so they notify the same way.

## Notes in the chat

Each task leaves a note in the chat that started it, so the result stays there after the banner is gone. `BackgroundTasks` writes the note through `onChatNote`, and `ChatStore.keepNote` appends it to that chat's conversation and shows it when that chat is open.

```
 task asks            --> note "Task asks"    text: the question
 task completed ok    --> note "Task done"    text: the report, 300 characters
 task failed          --> note "Task failed"  text: the report, 300 characters
 task stopped         --> no note
```

- The note is a `ToolStep` whose id is the task id and the status, so each status is kept once.
- Task reports are left out of the model's history for that chat (`transcriptMessage`), so a note is a record and not context.
- A task started from a chat gets that chat's background as its first message, marked as not an instruction: a side chat's title and pinned facts, and the summary of earlier turns folded out of the prompt, up to 1,200 characters. Then the last six messages follow, as before.

## Scoped approvals

An approval card can keep its answer for more than one request. Each option is narrower than **Always allow**.

```
 card: Allow for ->  This task     --> task grants       ends with the task, or after 24 h
                     This routine  --> routine's grants  every run of that routine
                     1 hour        --> approval-grants.json, until the hour ends
 Allow (once) ----->  nothing kept
```

- Only a request that is not "ask every time" can be granted this way (`ApprovalRequest.isGrantable`). The menu is not offered for one, and a spoken answer is always allowed once.
- A grant covers the same tool and action inside its scope: a folder and what is under it, a site and its subdomains, or a recipient. A grant with no scope covers every request of that action.
- A grant records the **risk ceiling** of the request it was given on: the classified risk the card shows (a read-only shell command is `read`). It covers a later request only if that request's classified risk is no higher, in the order `read`, `reversibleWrite`, `externalEffect`, `destructive`, `system`. Allowing `ls` for an hour never covers `rm`. Grants saved without a ceiling read as `reversibleWrite`, the safe choice: they keep covering harmless work and never a high-stakes request. **Always allow** keys on the same classified risk (`shell.run#read`).
- A coding agent's shell approvals (Claude Code, Codex) use their own action, `shell.agent`, so a chat shell grant or Always allow does not cover them.
- Settings → Privacy → Remembered permissions lists Always allow entries and live 1 hour grants with the time left, each with Remove. Only 1 hour grants are read back from `approval-grants.json` on launch; task and routine grants live with their task or routine.
- **Unattended runs** (`rick run --unattended`) use only their routine's grants. Global **Always allow** is ignored for them in Ask once mode. In Auto mode nothing asks. An unattended run declines at once what no grant covers.
- **Routine runs park and ask.** A routine run that needs an approval no grant covers waits, with the exact request, for the routine's own wait (`parkMinutes`, default 4 hours, up to 7 days). The card shows on the Mac and goes to the iPhone through the same `PhoneApprovals` record and `RemoteApprovalPolicy` as any other, carrying its risk. Allow resumes the run. Deny, or the wait running out, declines that step: the run goes on without it, says what it skipped, and finishes. The run's clock stops while it waits.
- A routine's grants are bound to the words of its prompt (`grants_hash`). Editing the prompt ends them. A grant given to a routine also lapses after 90 days.
- A request an unattended run declined that a grant could have covered is kept as a `BlockedGrant` for the run. When the run ends, the routine offers **Allow for this routine** (see [Proactive](proactive.md)).
- A routine file can carry grants from the start, from its `allow:` list (written with the `schedule` tool's `write`). They appear on the card that approves the file and are saved on the routine, and the person approves the exact list, again only when it or the file's steps change. Names must come from tools that can be low-risk (an unknown tool, or one such as `shell` or `mail`, is refused) and the grant's ceiling is `reversibleWrite`, matching the card's "only low-risk actions". Shell steps in a routine file are approved the same way, command by command, and that approval is not a grant (see [Routine files](routine-files.md)). A blocked run's **Allow for this routine** carries the declined request's own risk as the ceiling.
- Audit: `decidedBy` is `grant` for an action a grant let through, with `:<routine id>` added when the run belongs to a routine. A declined action is `policy`, with the same suffix.
- Each routine's row in the Routines tab lists its live grants under **Allowed while you’re away**, with Remove and Remove all.
- A routine run starts the same long-job chain as a background task when its time limit is over 10 minutes (`RoutineOptions.runsAsLongJob`): turns of up to 10 minutes under the routine's own token limit, until its checklist is done or the limit passes. It posts into the routine's own chat thread (`routine:<id>`, or its agent's thread when the routine belongs to a named agent), never into the day chat.

## Role crew

`task` with op `crew` and any of the brief fields `research`, `mail`, `mac`, `coder` starts up to 4 helpers on one goal, one per role. A helper waits queued until a slot is free. Each filled field is that helper's own brief. A coder takes `agent` and `directory` from the task's top-level fields.

| Role | What it does |
|------|--------------|
| Research | Reads the web, files and meetings. Read-only. |
| Mail | Reads mail, messages, calendar and contacts, and drafts. Every send still asks. |
| Mac | Desktop worker with a checker that verifies each result. 12 calls or 120 seconds. |
| Coder | Hands the work to Claude Code or Codex. A folder is required, and one approval card covers it. |

- The crew shows as one root in the Inbox with "N helpers working".
- The selected model judges each report against its brief. Research and Mail are retried once; a report still flagged asks **Use it anyway** or **Leave it out**.
- One merge produces the result, posted to the chat that started the crew.
- A crew stops at 60 minutes.
- **Working at once** in Settings is one fan-out limit (default 4) shared by tasks, helpers and routine runs.
- Helpers use the selected model; the coder helper uses its own agent's model.
- A "this task" grant on the crew covers its helpers.
- Crews do not survive a restart.

Code: `PK/RTools/DelegationTools.swift`, `PK/RChat/WorkerRole.swift`, `PK/REngine/Crew.swift`, `App/Core/CrewModels.swift`.

## Named agents

An agent is one of the base roles (research, mail, mac) with a persona on top: a prompt, a tool allowlist, a memory namespace and a folder. Ask Rick to create, rename, edit or delete one; the `agents` tool asks first, and deleting keeps the agent's folder and memories on disk. Profiles live in `~/.rick/agents.json`, a hand-editable file, up to 50 of them.

- **Never more than the base role.** Its tools are the base role's tools that the allowlist also names (an empty list keeps them all). Budget, approvals and read-only stay the base role's.
- **Own memory.** It reads the shared memory and its own `agent:<id>` namespace, and writes only there. See [memory.md](memory.md).
- **Own folder.** `~/.rick/agents/<id>/`. Renaming keeps the id, so the folder and memories stay with the agent.
- **Run one.** `task` with `named` starts a background task as that agent, and a crew member can be one too. Its tasks carry the agent's role id, so they list under it.
- **Routines.** Edit an agent to give it a routine id; that routine then runs as the agent, still unattended.

## Long jobs

`task` with `long` runs a chain of bounded turns on one task id, each still capped at 600 s. Files live in `~/.rick/jobs/<task id>/`:

- `goal.md` is written once, read-only, and pinned in the turn's instructions, which the context compactor never folds. The goal cannot change; a second write is refused.
- `progress.md` gets a note and checklist appended at the end of every turn. The next turn reads the goal and the latest note.
- `job.json` holds the chain state, so a restart resumes the job from its notes. Ordinary tasks that acted outside the app still stay interrupted.
- The job ends when a turn leaves no open `- [ ]` item, when you stop it (TaskControl), or at its wall-time ceiling. The ceiling is `longJobMinutes` in settings (default 30), or `minutes` for one job. The task's progress line shows "12 of 30 min".
- Away from the Mac, an approval pauses the run through BlockedRun; nothing is approved for you.

Code: `PK/RHome/AgentProfiles.swift`, `PK/RChat/WorkerRole.swift`, `PK/REngine/Engine.swift` (`startNamed`, `chainTurn`, `resumeLongJobs`).

## Take over

`TaskControl` (RChat) holds a delegated task by id.

```
 Take over ----> hold set -----> task reaches next TaskControl.checkpoint (TurnLoop, between calls)
                                      |  parks; TurnClock stops; worker timeout stops
 Hand back ----> hold cleared ---> resumes; the next calls in that round return
                                   "observe the current state first", so Rick looks before it acts
```

- **Pause points.** `TurnLoop` before each tool call, for the task and for its desktop worker (same task local). A call in flight finishes first. The banner says "Pausing after this step" until the task parks, then "You have control".
- **Only delegated tasks.** `Engine.launch` calls `TaskControl.begin`, `finished` calls `end`. A chat turn has no hold, so its behavior is unchanged.
- **Live view.** `DriverTurnGate` notes the window each driver call names. `TaskLiveView` looks at it every 2 seconds while the detail is open, through `LiveWindow` and the driver's `get_window_state` with `display_only`, so the window's own pixels come back whatever covers it and no snapshot a task holds is replaced; it skips a look while the driver is busy with a model's call. Rick's own windows are refused before the driver is asked.
- Stop, Stop Everything and quit cancel a parked task; the wait ends with cancellation.
- **Your own hands.** `Takeover` (RComputer) runs a listen-only tap from a turn's first act to its end, chat turns included. A key or click aimed at an app the turn drives, or any key, click, scroll or mouse travel once the turn has acted in the foreground, holds every driving turn with reason `hand`, abandons the driver call in flight (it answers `user_took_over`) and makes the gate refuse acts (`observe_first`) until the turn reads the screen again. Input to Rick's own windows (a click or key, or mouse travel and scrolling over them), input made before the turn's first act, and ⌘Esc never count. While the turn waits on an approval card only a key typed into an app it drives counts, so reaching the card or a notification's Allow is no takeover. A hand hold never lifts by itself; Rick waits until the person resumes. Needs Input Monitoring; without it the pill tip says Rick cannot pause.

```
 user key/click --> tap --> main: own window? --> takesOver(drive)? --> hold(hand) + cancel in-flight
                                                                         |
 Resume ---------> hold cleared --> next act refused until get_window_state <--+
```

## Sentinel

```
 tool call --> destination? --> mode applies? --> block list --> allow list --> ask (Approver)
 web fetch, browse open,        background: task, routine,      refuse        pass         "Allow this domain"
 HTTP MCP call, shell URLs,     subagent, external MCP, any                                saves to the allow list
 wait_until url_contains        unattended run. all: every turn.
```

- Settings: `sentinel_mode` (`background` default, `all`, `off`), `sentinel_allow`, `sentinel_block`. Edited in Privacy, Advanced.
- A list entry covers its subdomains; the most specific entry wins and a block beats an allow of equal length.
- Entry points: `ToolGate.sentinel` for `web` and `browse`, `ShellTool` (any `scheme://` address, and bare hosts, IPv4 addresses, `user@host` and `host:path` after `curl`, `wget`, `nc`, `ssh`, `scp`, `sftp`, `rsync` or `ftp`), `wait_until` `url_contains` when the wait is set, `callMCP` through `Sentinel.destination` for HTTP servers. Only an address literal is "this Mac" (`127.attacker.com` is a public name).
- Requests that cannot stop to ask are refused when they go to a new domain: a `web fetch` redirect (`LiveFetcher.judgeRedirect`), and in `browse` any top-level navigation a link, form, redirect or script starts (`NavigationGuard`, DevTools `Fetch.requestPaused`, judged before the request leaves). The model is told to request the domain directly, which asks. A popup is checked once it has loaded and cleared unread.
- Not covered: the search service behind `web search` (the model provider's own search, or Tavily on your key) and shell commands that reach the network without saying so. The shell approval card still shows the full command.
- Auto approval mode asks nothing, so only the block list applies, except in an unattended run (routine, `rick run --unattended`): nobody can answer, so a new domain is declined in every approval mode.

## Show Rick how

```
 start (menu)          --> DemoRecorder: app activations, clicks (AX role + name), menu paths,
                           typed runs, shortcuts, browser page addresses
 stop ---------------> DemoSkillDrafter --> review window (name, description, steps, optional daily routine)
 save ---------------> SkillLibrary.install  ~/.rick/skills/<name>/SKILL.md  (+ RoutineStore.add)
```

- Events come from a global mouse and key monitor and workspace notifications, read in order off the main actor. Accessibility reads have a 0.3 second messaging timeout and run through `bounded`.
- Skipped: Rick's own windows, password fields (only "a secret was entered" is kept), and text that looks like a key or code. Page addresses lose their query and fragment.
- Typing needs Input Monitoring. Without it the bar says so and clicks, menus and addresses still record.
- One recording holds 300 steps. A recording bar floats on every Space with Stop and Cancel.
- Replay: saving also writes `procedure.json` beside `SKILL.md`. The `replay_demo` tool (`name`: the skill name) plays it back as ordinary driver actions, each control found by title and role in a fresh `get_window_state`, never by position. Every action keeps the usual path: the "Let Rick control apps" switch, destructive asks, a check. A refusal, a failure, a no-change result or a control that is missing or ambiguous stops the replay and says which step. Password and uncaptured fields, page addresses and keys the tool cannot press are not replayed; a step that needs the person stops the replay. The skills list has a Replay button that starts it as a background task, so Stop Everything ends it.

## Verification

The engine, role and store logic is covered by the RickKit tests (`swift test` in `Packages/RickKit`). The live app paths are not, so try these by hand: a background task that uses an app (Take over, Hand back, live view), a new domain in a background task, and a short demo with a password field in it.
