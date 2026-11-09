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
        History > Tasks   TaskNotifier    TaskDetailView    Take over / Hand back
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

`DelegateInbox` (App/Chat) follows the task store every 3 seconds while the tab is visible, and the approver and `TaskControl` live. Per task it reads new events only (a cursor per task), keeping the plan from the last `update_plan` result and the target.

```
 Needs you   pending approvals (Approve / Deny / Allow this domain), questions (options + free answer)
 Running     queued, running, waiting, needsApproval, paused  (status line, plan bar, elapsed, Take over, Stop)
 Done        completed, failed, cancelled, needs review        (Resume with fresh observation)
```

- Status line order: hold, approval, question, tool in use plus progress, then how it ended.
- Approve stays off for half a second on a high-stakes card, as on every other surface. Inline cards never offer "Always allow" except for a Sentinel domain.
- Resume: a background task goes to the engine (`TaskDelegating.resume`, the `resume` op); a worker checkpoint goes through the chat as before.
- The target badge reads Mac unless the task's events carry the engine's `Runs in a sandbox VM` notice.

### Hooks for the sandbox target

- Badge: `DelegateInbox.apply(_:to:)` sets `Digest.target`. When `TaskRecord` gains a `target` field, read it there and drop the notice test.
- Live view: shown only when `Digest.target == .mac`. A sandbox task needs its own source in `TaskLiveView.look()` (the VM's `get_window_state` capture).
- Take over: `TaskControl` holds by task id, so it already pauses a sandbox task at its next call. Pointing the person's input at the VM is not built.

## Notifications

`TaskNotifier` posts for background tasks only, and never while the notch shows the task.

```
 approval   category task.approval   Approve / Deny / Open   (low-risk, ask-once only; the rest Open)
 question   category task.question   Reply / Open
 finished   category task          Open   (finished, failed, stopped at its limit)
```

Permission is asked when the first background task starts (`BackgroundTasks.onStarted`). Approvals are time sensitive; Focus decides what shows. A banner response is judged again against the live approval, so a stale or forged one does nothing. Sentinel questions are ordinary approvals, so they notify the same way.

## Take over

`TaskControl` (RChat) holds a delegated task by id.

```
 Take over ----> hold set -----> task reaches next TaskControl.checkpoint (TurnLoop, between calls)
                                      |  parks; TurnClock stops; worker timeout stops
 Hand back ----> hold cleared ---> resumes; the next calls in that round return
                                   "observe the current state first", so Rick looks before it acts
```

- **Pause points.** `TurnLoop` before each tool call, for the task and for its desktop worker (same task local). A call in flight finishes first. The banner says "Pausing after this step" until the task parks, then "You have control".
- **Auto-detect.** Computer use goes background first and uses the real mouse and keyboard only when an app ignores background input. While it does, `UserTakeover` refuses an action when the person moves the mouse or presses a key. For a delegated task `RickComputerDriver.call` then holds the task (reason `hand`) and tells the model to continue with its next call, instead of leaving it to give up. A chat turn waits in the pill for Resume or Stop.
- **Only delegated tasks.** `Engine.launch` calls `TaskControl.begin`, `finished` calls `end`. A chat turn has no hold, so its behavior is unchanged.
- **Live view.** `RickComputerDriver.call` notes the window each call names. `TaskLiveView` captures it with `WindowCapture` every 2 seconds while the detail is open; password managers and the sign-in screen are refused by the capture itself.
- Stop, Stop Everything and quit cancel a parked task; the wait ends with cancellation.

## Sentinel

```
 tool call --> destination? --> mode applies? --> block list --> allow list --> ask (Approver)
 web fetch, browse open,        background: task, routine,      refuse        pass         "Allow this domain"
 HTTP MCP call, shell URLs,     subagent, external MCP, any                                saves to the allow list
 wait_until url_contains        unattended run. all: every turn.
```

- Settings: `sentinel_mode` (`background` default, `all`, `off`), `sentinel_allow`, `sentinel_block`. Edited in Privacy.
- A list entry covers its subdomains; the most specific entry wins and a block beats an allow of equal length.
- Entry points: `ToolGate.sentinel` for `web` and `browse`, `ShellTool` (any `scheme://` address, and bare hosts, IPv4 addresses, `user@host` and `host:path` after `curl`, `wget`, `nc`, `ssh`, `scp`, `sftp`, `rsync` or `ftp`), `wait_until` `url_contains` when the wait is set, `callMCP` through `Sentinel.destination` for HTTP servers. Only an address literal is "this Mac" (`127.attacker.com` is a public name).
- Requests that cannot stop to ask are refused when they go to a new domain: a `web fetch` redirect (`LiveFetcher.judgeRedirect`), and in `browse` any top-level navigation a link, form, redirect or script starts (`NavigationGuard`, DevTools `Fetch.requestPaused`, judged before the request leaves). The model is told to request the domain directly, which asks. A popup is checked once it has loaded and cleared unread.
- Not covered: the search engine behind `web search` and shell commands that reach the network without saying so. The shell approval card still shows the full command.
- Auto approval mode asks nothing, so only the block list applies, except in an unattended run (routine, `rick run --unattended`): nobody can answer, so a new domain is declined in every approval mode.

## Show Rick how

```
 start (menu or inbox) --> DemoRecorder: app activations, clicks (AX role + name), menu paths,
                           typed runs, shortcuts, browser page addresses
 stop ---------------> DemoSkillDrafter --> review window (name, description, steps, optional daily routine)
 save ---------------> SkillLibrary.install  ~/.rick/skills/<name>/SKILL.md  (+ RoutineStore.add)
```

- Events come from a global mouse and key monitor and workspace notifications, read in order off the main actor. Accessibility reads have a 0.3 second messaging timeout and run through `bounded`.
- Time Travel's event sources were not reused: they read no characters or click targets, by design.
- Skipped: Rick's own windows, password managers and banking apps (`SensitiveAppList`), password fields (only "a secret was entered" is kept), and text that looks like a key or code. Page addresses lose their query and fragment.
- Typing needs Input Monitoring. Without it the bar says so and clicks, menus and addresses still record.
- One recording holds 300 steps. A recording bar floats on every Space with Stop and Cancel.

## Verification

Compile only; nothing here has been run or tested. The first things to try by hand: a background task that uses an app (Take over, Hand back, live view), a new domain in a background task, and a short demo with a password field in it.
