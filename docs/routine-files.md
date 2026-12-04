# Routine files

A routine is a markdown file in `~/.rick/routines/`. The file is the routine: Rick reads it, runs it on its schedule, and never keeps a second copy that can disagree. Change a routine by asking Rick, or by editing the file in any editor. The Routines tab shows a routine read-only; there is no form.

```
 ~/.rick/routines/*.md ---- watcher + reconcile ---->  routines table (a cache: path + SHA-256 of the bytes)
 ~/.rick/HEARTBEAT.md  -------------------------------->  hb_main row                  |
        ^                                                                              v
   schedule write (card) | your editor | rick routines add          Scheduler tick -> claim slot -> run
        ^                                                              steps first, then the prompt
   iPhone: a proposal on the synced row, applied by the Mac
```

Reminders, timers and follow-ups are not files: `schedule` keeps making them as rows. So are the routines Rick keeps for itself (a goal's daily work, a habit's "open this site", the demo). They show as **Managed by Rick** and cannot be edited.

## The file

Frontmatter between two `---` lines, then the prompt Rick runs each time (the body). A file with `steps` may have no body.

```markdown
---
name: Morning brief
schedule: weekdays 08:00
notify: worth-it
minutes: 5
---
Read my calendar for today and my unread mail from the last 12 hours.
Tell me the three things that matter most, in under 80 words.
If nothing needs me, reply exactly ROUTINE_OK.
```

Rick adds `id: r_xxxxxxxx` the first time it saves a file. Leave it alone: it keeps the routine's history, runs and grants across renames.

The format is a strict YAML subset (`MiniYAML`): two-space maps and lists, `[a, b]` and `{k: v}` collections, plain, single and double quoted strings, `|` and `>` blocks, comments. Tabs, anchors, tags, duplicate keys and keys Rick does not know are refused with a line number, and the message for an unknown key lists the valid ones. Limits: 64 KB a file, 20 steps, the first 500 files of the folder, 100 prompt routines.

| Key | Meaning |
|---|---|
| `name` | 1 to 80 characters, one line. Default: the file name |
| `schedule` | Required unless `trigger` is given (then `every 5m`). Forms below |
| `zone` | An IANA zone such as `Europe/Berlin`. Omitted, it follows this Mac |
| `missed` | `run` (default, once on return) or `skip` |
| `trigger` | A check that decides whether the prompt runs at all, below |
| `where` | `mac` (default) or `anywhere` (the Mac if awake, else an iPhone). Always `mac` with steps |
| `notify` | `always` (default), `worth-it` (only when it matters) or `silent` |
| `minutes` | 1 to 1440. Over 10 it is a long job. With steps it bounds the step phase (default 10) |
| `tokens` | 1000 to 2,000,000 output tokens for the run, llm steps included |
| `model` | `provider:id`. An explicit choice for this routine only, never a fallback |
| `retries`, `retry_delay` | 0 to 5 retries after a failure and the wait before the first (default 5m, doubling). A retry runs the steps again from the start |
| `park` | How long an approval waits for an answer, 1 minute to 7 days (default 4h) |
| `goal` | A goal id this routine works on |
| `allow` | Up to 5 low-risk `tool.action` names the run may use with nobody there, such as `files.write` |
| `steps` | Deterministic steps, below |

Whether a routine is switched on is not in the file. It is the switch in Routines, so flipping it never changes the file. A file Rick wrote starts on. A file you drop into the folder starts off, with "New file, switch on to start", because a file appearing on disk is otherwise a silent way to schedule an unattended prompt.

### Schedules

```
every 30m | every 2h | every 1d                 interval, 1 minute to 366 days
daily 08:00 | weekdays 08:00 | weekends 09:30 | mon,wed,fri 17:30
once 2026-12-24T09:00                          local time unless an offset is given
"30 8 * * 1-5"                                 cron: minute hour day-of-month month day-of-week
```

Cron takes `*`, lists, ranges, steps (`*/15`, `10-50/10`) and names (`jan`, `mon-fri`); Sunday is 0 or 7; when both day fields are restricted either may match. It runs in `zone`. A time that does not exist on a daylight-saving day runs at the next valid time, a repeated one at the first.

### Triggers

A trigger is checked at each schedule slot, in code. A quiet result costs no model call.

```yaml
trigger:
  on: mail-changed       # file-changed | calendar-changed | calendar-lead | task-finished | mail-changed | messages-changed
  query: invoice         # mail, messages, calendar-lead: words to match, up to 80 characters
  path: ~/Documents/x    # file-changed
  hours: 24              # calendar-changed look-ahead, 1 to 336
  minutes: 15            # calendar-lead
```

What changed is passed to the prompt as fenced data. The prompt never takes instructions from it.

### Steps

Steps run before the prompt, one after another. No model is involved unless a step is `llm`. Each has an `id` (`[a-z][a-z0-9_]*`, unique), exactly one action, and optional `when`, `timeout`, `on_error: stop|continue`, `max_output` and `report: true`.

| Action | Does |
|---|---|
| `tool: name` with `args: {…}` | Calls one of Rick's tools with fixed arguments. Its own approvals still apply and an unattended run parks on them. `shell`, `schedule`, `settings`, `models`, `connections`, `task`, `agents` and `memory_edit` are not allowed |
| `run: "command"` with `cwd`, `env`, `stdin`, `parse: json` | A shell command through `/bin/zsh -lc`. Exit status nonzero fails the step. Needs approval, below |
| `llm: "prompt"` with `input`, `schema`, `max_tokens` | One model call with no tools, on the model you selected. `schema` is a JSON Schema subset; the output is checked and repaired once |
| `approval: "message"` with `preview`, `on_decline` | Pauses the run until you answer on the Mac or iPhone. It survives a quit |

Later steps read earlier output as `$id.text`, `$id.json` (then `.field` or `[0]`), `$id.ok`, `$id.exit`, `$id.approved`, `$trigger.text` and `$run.slot`; inside a longer string use `${id.json.field}`. `when` takes one clause: `$ref`, `!$ref`, `$ref == x` or `$ref != x`. A step whose output is exactly `ROUTINE_OK` ends the whole run quietly.

Data never goes into a shell command line. A command is static text; data reaches it through `stdin` or `env`. That is what keeps what you approved the same as what runs.

Each output is cut to `max_output` (default 16 KB, at most 64 KB) and a run keeps at most 256 KB. If there is a body, one normal agent turn then runs the body with the outputs fenced as data, and writes the result. With no body the result is the output of the step marked `report: true`, else the last step.

```markdown
---
name: Weekly expense digest
schedule: "0 17 * * 5"
zone: Europe/Berlin
allow: [files.write]
steps:
  - id: fetch
    run: ~/bin/export-expenses --since 7d --json
    parse: json
  - id: digest
    llm: Total the expenses and list every single item over 200 EUR.
    input: $fetch.json
    schema: {type: object, required: [total, big], properties: {total: {type: number}, big: {type: array, items: {type: string}}}}
  - id: ok
    approval: "Save the digest? Total ${digest.json.total}."
    preview: $digest.text
    when: $digest.json.big
  - id: save
    tool: files
    args: {action: write, path: "~/Documents/digests/week.txt", text: "${digest.text}"}
    when: $ok.approved
---
```

### Quiet runs

A reply (or a step output) that is exactly `ROUTINE_OK`, or that token with at most 300 characters of acknowledgement at the start or end, is a quiet run: no banner, no unread mark, no message in the thread. The run is still recorded. Use it with `notify: worth-it` for "nothing to report".

## Approval of shell and allow

Rick never runs a shell step, and never applies an `allow` list, that you have not approved. The approval belongs to the file's **steps and allow list**, not to its bytes, so changing the schedule, the prompt or the name does not ask again; changing a command, adding a step or changing `allow` does.

- A card shows every command exactly as it will run (hidden characters are made visible), its working folder, every `env` value and `stdin` it sets, the risk, the `allow` list, and says it runs on every run with no further asking until the steps or allow list change.
- It always asks, even on Auto and with "Let Rick act freely". An unattended run parks on it like any approval, on the Mac and the iPhone.
- When Rick writes the file with `schedule write`, allowing that card is the approval, so Rick's own edit does not ask twice. When you edit a file by hand, the next run (or `rick routines approve ID`) shows the card first. Declined or unanswered, the run is skipped as blocked with "The routine file changed and was not approved."
- What Rick never does (`sudo`, erasing a disk, piping a download into a shell) can never be approved, and neither can payments or bulk deletes outside the workspace. Each shell step is checked again when it runs.
- This is the only place a routine runs shell, and only after this approval. Skills never execute scripts (see [Skills and MCP](skills-and-mcp.md)). The model's own `shell` tool inside a routine keeps today's rule: an unattended approval parks or is declined.
- The approval is stored on this Mac only, is not synced, and is not a grant: it cannot make `shell` allowed anywhere else. A shell command that writes into `~/.rick/routines` or `HEARTBEAT.md` always asks.

## Changing a routine

- **Ask Rick.** `schedule read` returns the file; `schedule write` sends the whole file back. Rick should always read before it writes, and the write card shows the diff against the current file (at most 80 lines, then a count). The file is checked before the card: errors come back to the model with line numbers. A routine cannot write routines. Cancelling a routine moves its file to `~/.rick/routines/.trash/`. On the iPhone a write is a proposal the Mac applies (shell steps and `allow` entries are approved on the Mac) and a routine file cannot be removed; do that on the Mac.
- **Edit the file.** Any editor. Rick watches the folder and checks every 15 seconds, on launch, on wake and when the app comes forward. A file with an error shows as **Broken** with its line, stops running until fixed, and keeps its place. A file you delete is removed from Routines after a moment (an editor that saves by deleting and recreating is not mistaken for a delete). Rename a file and the routine follows by its `id`.
- **The command line.** `rick routines add` writes a file, `show ID` prints the path and text, `path` prints the folder, `validate PATH` checks a file without Rick (exit 1 and every problem with its line), `reload` reads the folder now, `approve ID` shows the approval card. `list` has a `FILE` column and marks broken files and files that need approval.
- **The iPhone.** Files live on the Mac. A phone's `schedule write` stores a proposal on the routine's synced row; the Mac applies it if the file is unchanged since the phone read it, else says "The file changed on the Mac. Ask again." Until then the phone shows "Waiting for your Mac". A phone can read the last synced text offline, cannot delete a file, and cannot run shell. Files with steps always run on the Mac.

## The heartbeat

`~/.rick/HEARTBEAT.md` (routine id `hb_main`) is one standing checklist Rick runs on a timer. It is off until you switch it on, never runs on the phone, and costs no model call on a tick where nothing is due.

```markdown
---
every: 30m
active: "08:00-22:00"
tasks:
  - name: inbox
    every: 30m
    prompt: Check mail for anything urgent or time-sensitive from the last hour.
  - name: calendar
    every: 2h
    prompt: Look at the next 4 hours of my calendar. Flag a meeting that needs prep.
---
Keep alerts to two lines. If nothing needs attention, reply exactly HEARTBEAT_OK.
```

`every` is the tick (default 30m, at least 5m). `active` is a local window and may wrap midnight; outside it, and in quiet hours, ticks are skipped. Each task is due when its own `every` has passed since it last ran; a tick with nothing due is recorded quiet and costs nothing. The body is added to every heartbeat prompt (with no `tasks` it is the whole checklist). It has no steps, trigger or cron. A file with no tasks and an empty body does nothing. `HEARTBEAT_OK` (or `ROUTINE_OK`) as the reply is a quiet run.

The heartbeat may wake a sleeping Mac to run, as any routine that waits for this Mac does. Keep `every` as long as the checklist can stand, because every tick is a reason to wake it.

## Existing routines

On the first launch with this feature Rick writes each of your prompt routines to its own file, with its id, runs, grants, switch and next time unchanged. A routine whose file cannot be written and read back identically is left as it was and logged; nothing is lost. See [Proactive](proactive.md) for how routines run, and [Delegate](delegate.md) for grants and approvals.
