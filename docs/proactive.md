## Nudge engine

One owner decides every unprompted thing Rick says: `ProactiveCenter` (`Packages/RickKit/Sources/RHome/ProactiveCenter.swift`), judged by the pure `ProactivePolicy` (`ProactivePolicy.swift`). Producers submit a `Suggestion` and never show anything themselves. The notch and the notification fallback only draw what the center holds. `RickCore.proactive` is the one instance.

```
 producer (reminder, promise, follow-up, memory, side chat, routine, meeting)
        |  submit(Suggestion, perform:)
        v
 +--------------------------------------------------------------+
 | ProactiveCenter.submit                                       |
 |  already waiting?  -> refresh in place (duplicate)           |
 |  ProactivePolicy.decide(snapshot of the world)               |
 +----------+---------+------------+-------------+--------------+
            |         |            |             |
         silent   briefOnly     deferred     pill / pill+notification
         (dropped) (briefQueue) (held until   |
                       |         allowed)     v
                       |            |      current  + queue ("N more")
                       |            |         |  compact pill under the notch
                       v            |         |  tap -> card in the panel
              takeBriefQueue()      |         v
              ("brief me")          |   Yes / row action -> producer's handler
                                    |   Not now  -> snooze 4 h (20 min if urgent)
                                    |   Never    -> blocks id and pattern, saved
                                    v
                     tick() every 15 s and on every notch change:
                     expired -> dropped, unanswered pill -> held list after 10 min,
                     meeting/fullscreen/Focus appears -> pill parked,
                     first allowed moment -> shown
```

Decision order, first match wins:

| # | Check | Result |
|---|---|---|
| 1 | Master switch off | silent (off) |
| 2 | Empty title, or an empty card | silent (empty) |
| 3 | Past its expiry | silent (expired) |
| 4 | "Never for this" on its id or pattern | silent (declined) |
| 5 | Snoozed by "Not now" | deferred (snoozed), judged again when the snooze ends |
| 6 | Its source switch is off | silent (source) |
| 7 | Shown in the last 24 h (saved ledger) | silent (duplicate) |
| 8 | Urgent, and a suppression is active | deferred, never shown during it |
| 9 | Urgent, no suppression | pill and notification. Ignores volume, budget, cooldown, boot hold and quiet hours; not counted against the budget |
| 10 | Score under 0.4 (confidence, less 0.15 for low urgency) | silent (lowConfidence) |
| 11 | fyi | briefOnly |
| 12 | Volume off | briefOnly |
| 13 | Score under the volume's threshold plus the budget ramp | briefOnly (lowConfidence) |
| 14 | First 2 minutes after launch | briefOnly (boot) |
| 15 | Quiet hours | briefOnly (quiet) |
| 16 | Meeting, fullscreen, Focus, notch open, or dictation or a reply running | briefOnly (the suppression) |
| 17 | Less than 5 min (scaled by volume) since any pill, or inside the kind's cooldown | briefOnly (cooldown) |
| 18 | Today's budget used up | briefOnly (budget) |
| 19 | Otherwise | pill, or pill and notification when no notch can show a pill |

Volume sets the numbers. Nothing is hardcoded in the UI.

| Volume | Daily budget | Confidence needed | Spacing |
|---|---|---|---|
| Off | 0 (urgent only) | held only | x2 |
| Low | 2 | 0.85 | x2 |
| Normal | 5 | 0.70 | x1 |
| High | 10 | 0.55 | x0.5 |

The threshold climbs by up to 0.15 as the day's budget fills, so the last nudge of a day must be a better one. The budget is per calendar day. Base cooldowns: reminder 10 min, promise, follow-up and other 30 min, memory 45 min, meeting none; side chat and routine offers 30 min like other. After 2 dismissals in a row of a kind, each further dismissal doubles that kind's cooldown, up to a day; an accepted suggestion ends the streak, and a streak older than 3 days is forgotten. Quiet days produce nothing: nothing submitted, or nothing above the threshold, shows no pill, no badge and no notification.

**Suppressions** (`ProactiveSuppression`): a meeting recording or being offered (`MeetingController`), a fullscreen app (`NSApp.currentSystemPresentationOptions`), a notch panel open, talking to Rick (dictation, or a reply running; typing in the composer needs the notch open, so it is covered by the open panel), and a macOS Focus (`INFocusStatusCenter`, read only after the person allowed it; it is asked for when "Stay quiet during a Focus" is turned on, never unprompted, and macOS reports nothing otherwise, so Focus then counts as off). Non-urgent items blocked by one go to the held list, because by the next calm moment they are no longer timely. Urgent items are queued, not dropped: they wait at the front and show at the first allowed moment (checked every 15 seconds and whenever the notch opens or closes), unless they expire first, so a producer should give an urgent item an expiry. A pill already up when a meeting, fullscreen app or Focus begins is parked and returns when it ends. An open notch or typing does not take back a pill the person is already looking at. Quiet hours are softer than these: urgent items pass them.

**Surfaces.** A closed notch floats the compact pill (the kind's icon, the title, "+N" for the queue, and a cross that means Not now). Tapping it opens the panel on Chat with the card in the pill's slot: title, detail or sections of rows, the producer's buttons, then Hide, Not now and Never for this, and "N more waiting". The card scrolls inside the room the canvas leaves, so the buttons stay on screen. A hover-opened panel does not expand a waiting suggestion; the pill returns when it closes. Where no pill can float (dictation holding the pill, or another display's panel open) the notch pulses with a sparkle badge, like a waiting meeting offer, and the badge or handle opens the card. When the decision says notify and macOS notifications are already allowed (the engine never asks for permission), the `suggestion` category posts a banner with Yes (the primary action) and Not now; a tap opens the card. A card is generic: `Suggestion.card` is `SuggestionCard(sections:)`, each section holding rows with their own actions, so any producer can reuse it.

**Settings.** Settings, General, Proactive (the sources, Focus and log under its Advanced). Everything is one `proactive` object in `~/.rick/settings.json`:

| Key | Default |
|---|---|
| `proactive.enabled` | true. The master switch: off clears what waits, cancels banners and silences all of it |
| `proactive.volume` | `normal` (`off`, `low`, `normal`, `high`) |
| `proactive.reminders`, `promises`, `follow_ups`, `side_chats`, `routines` | true. `routines` covers a blocked routine and a habit offer |
| `proactive.quiet_hours`, `quiet_start_minute`, `quiet_end_minute` | false, 1320, 480 |
| `proactive.respect_focus` | true |

Stop Everything calls `clearPending()`: pills, parked and waiting items and their banners go, and nothing is blocked or counted as a dismissal. A reminder you set is never cleared by it, and neither the master switch nor `proactive.reminders` silences one: with them off it arrives as a notification, and one that expires unseen is notified too. The master switch also clears the held list, except reminders. Old `brief`, `morning_brief` and `evening_brief` keys in `settings.json` are ignored and dropped on the next save, and `~/.rick/proactive/briefs.json` is no longer read or written. It governs the nudge engine; meeting offers, task notifications and memory suggestions keep their own switches.

**State** is under `~/.rick/proactive`, so Delete All Data removes it: `state.json` holds the declined set (Never entries, snoozes), the delivered ledger (7 days), dismissal streaks, last shown times and today's count; `history.jsonl` is the tuning log, capped at 500 lines. Each line is a decision (`silent`, `briefOnly`, `deferred`, `pill`, `pillAndNotification`, with its reason) or an answer (`accepted:<action>`, `chosen:<action>`, `dismissed:<action>`, `notNow`, `never`, `ignored`, `expired`, `withdrawn`, `cleared`), with the kind, urgency, confidence and the title cut to 80 characters, and never the detail. Delete All Data removes it. Settings shows the last dozen under Recent activity, a reset for Never entries, and a test suggestion.

**For producers (wave 2).**

```swift
let center = core.proactive   // ProactiveCenter, main actor
let decision = center.submit(
    Suggestion(id: "promise.alex.2026-11-06", kind: .promise, urgency: .normal, confidence: 0.82,
               title: "Reply to Alex?", detail: "You said you would send the deck.",
               links: .init(chatId: chat), expires: tomorrow, audience: .needsYou,
               actions: [.init(id: "draft", label: "Yes", role: .primary), .init(id: "open", label: "Open", role: .secondary)],
               pattern: "promise:alex"),
    perform: { actionID in /* "draft": Rick drafts, the person sends */ })
center.withdraw(id: "promise.alex.2026-11-06")    // no longer relevant
let held = center.takeBriefQueue()                // what "brief me" lists, best first
```

Use a stable id (the same thing gives the same id), give urgent items an expiry, and put what "Never for this" should also block in `pattern`. Check `center.isEnabled` before doing work only a nudge would use. Resubmitting a waiting id refreshes it, so a watcher may submit freely. A test or a producer's tests pass `ProactiveEnvironment` (clock, calendar and each suppression as closures) and `home: nil` for an in-memory center.

## Suggestions from chats, memory and routines

Five suggestions come from outside the nudge producers above. Each is an ordinary `Suggestion` and goes through `ProactiveCenter.submit` and the decision order in the table, so the volume, budget, quiet hours and suppressions apply to it.

| Suggestion | Id | Kind, urgency, confidence | Yes does | Notes |
|---|---|---|---|---|
| Side chat offer | `side-chat.<chat id>` | side chat, low, 0.6 | **Move** starts a side chat with a brief made from the lines about the topic, and leaves a link in the chat | Offered once per chat, expires in 24 h. Rated 0.6 and low, so the policy keeps it out of the pill and it waits in the held list for "brief me". Follows `proactive.side_chats` |
| Habit routine | `habit:<key>` | routine, low, 0.7 | **Make routine** creates a daily weekday routine at the habit's time, switched off | Offered from `HabitSuggester` after 3 minutes, then every 6 hours. Not now brings it back after 21 days, Never stops it. Needs `sources.habits` and `proactive.routines` |
| Blocked routine run | `routine.blocked.<routine id>` | routine, normal, 0.8 | **Allow for this routine** saves the declined actions as grants on the routine | Only for approvals a routine run declined (the person said no, or no answer came in time) that a grant could cover. Expires in 3 days. Follows `proactive.routines`. The grant chip shows on the routine row at once |
| Learned notice | `memory-learned-<hour>` | memory, low, 0.95 | **Review** opens Memory. **Undo** reverts that hour's learned facts and lessons | One notice per hour, refreshed in place as more is learned. Undo also stops those facts being offered again, and refreshes Learned today. |

**Side chat offer.** After a turn in a main chat, `SideChatOffer` looks once. It offers when the chat ran three or more background tasks, or when at least two of the message's longest distinct words (up to three, five letters or more) also turn up in another chat from the last 14 days that was last active on another day. A side chat itself is never offered.

**Habit routine.** `HabitSuggester` asks `SourcesService.habitCandidates` for an app or site first used at about the same time on at least 3 of the last 10 weekdays, within one hour. Nothing is offered while **Suggest routines from my habits** is off. The routine is only drafted on Yes, and it stays off until the person turns it on.

**Blocked routine run.** When an unattended run declines an approval that a grant could allow, the approver keeps a `BlockedGrant` for it. When the run ends, `RickCore.routineBlocked` submits one suggestion for the routine. It names the first distinct action asked and counts the others.

```
 unattended run --> approval asked --> no grant covers it --> declined, grant kept for the run
                                                                     |
 run ends -----> routineBlocked --> "Routine got blocked: Allow ... for this routine?"
                                                                     |  Allow for this routine
                                                                     v
                                              RoutineStore.grant(routine, [ApprovalGrant])
```

**Learned notice.** Facts Rick saves on its own, and lessons it keeps from corrections, are announced through one notice per hour (`MemorySuggester.announce`). The notice is `Learned: <fact>` for one item or `Learned N things` with each item as a line.

## Brief on demand

Rick does not post a morning or evening brief by itself. "Brief me" calls the `brief` tool (`Packages/RickKit/Sources/RTools/BriefTool.swift`), which uses `BriefBuilder` (`Packages/RickKit/Sources/RHome/DailyBrief.swift`) to build the same card in code with no model and hands its rows to the model as text. The app reads the real stores in `App/Core/BriefReads.swift`. Morning is picked before 18:00 and evening from then on, or the person says which.

```
 "brief me"  ->  brief tool (confirm first when the turn leaves this Mac)
        v
 BriefBuilder.gather   (the only async part, each source answers [] on failure)
  calendar, reminders, meetings, tasks, follow-ups
        |
        v
 BriefBuilder.build(gathered, queued: center.takeBriefQueue())     pure
        v
 rows as text, 5 per section then "+N more"; nothing to show says so
```

**Rick noticed** is the held list: non-urgent suggestions the engine judged not worth a pill (below the volume's bar, fyi, quiet hours, a suppression, cooldown, budget) and pills nobody answered for 10 minutes. Reading a brief takes them, so each shows once. The list holds at most 20 and drops anything older than 24 hours or past its own expiry. A held item keeps its words but not its buttons. On a cloud model the list is neither read nor taken, like meeting items.

## Tools and scheduling

Rick sets things for later with these model tools. All of them live in `RTools` and are covered by `RToolsTests`, `RStoreTests` and `REngineTests`.

```
 schedule --> ScheduleService --> RoutineStore  (every item, told apart by its action)  --> Scheduler tick --> fire
                                                    remind  -> host.fireReminders (a notice)
                                                    prompt  -> a task, or the chat it continues (follow-up)
 wait_until --> WaitStore  (a file, a page or a process: a condition, not a time)
```

### One list: routines

Reminders, timers, follow-ups and routines are rows of one table, `routines` in the main database (`rick.sqlite`). A row is a schedule plus an action.

| Field | Meaning |
|---|---|
| `schedule_json` | `once`, `every`, `daily` or `cron` (`RoutineSchedule`) |
| `action` | `remind` shows a notice at the time and waits for the person to finish or snooze it; `prompt` runs `prompt` as a task (a routine), or, with `task_id` set, continues that chat or task once (a follow-up) |
| `options_json` | How a prompt routine runs (`RoutineOptions`): `location` (`needsMac` or `anyDevice`), `notify` (`always`, `worthIt`, `silent`), `tokens`, `minutes`, `model`, `retries`, `retryBackoff`, `parkMinutes`, `goalID`. One JSON column, synced as part of the definition. A routine made before it reads as `needsMac`, notifying always, with the standard limits |
| `retry_next`, `retry_attempt`, `grants_hash` | The schedule's own next time while a retry is pending, which retry this is, and the hash of the prompt the grants were given for |
| `name`, `prompt` | A reminder's own words (one line, up to 200 characters) and its reason (up to 500, optional); a routine's name (80) and what it runs |
| `file_path`, `file_hash`, `file_text`, `file_summary` | For a routine that is a file: where it is, the SHA-256 of its bytes, its text and what was understood from it. The row is a cache of the file, see [Routine files](routine-files.md) |
| `status` | `open`, `snoozed`, `done`, `dismissed`. A repeating item stays open |
| `timer` | A once reminder that is read aloud when it ends. `timer_start` of the `system` tool makes one |
| `notified_at`, `completed_at` | When a reminder was last shown and is still waiting on the person; when it ended |
| `chat_id`, `meeting_id`, `task_id` | What it links back to |

IDs are `r_` and 8 hex. Reminders and follow-ups made before the merge keep their `rm_` and `w_` ids, so a meeting action item that points at one still finds it (`RoutineStore.owns`). At most 2,000 items are live; at most 100 of them are routines that start tasks of their own (follow-ups and reminders are not counted there); the newest 500 finished or dismissed once items are kept, older ones are removed with their runs. Partial indexes cover the due, awaiting and ended reads, so a page is O(log n + limit) and thousands cost no more than a screenful. Completing a repeating reminder moves it to its next time instead of ending it.

**Firing.** The scheduler is the only timer. Each tick surfaces every enabled `remind` item whose time has come, 50 at a time, and hands them together to `EngineHost.fireReminders` (the app sets it to `ReminderFiring.fire`). Claiming is `RoutineStore.settle`: it inserts the run row for that slot, which is unique, and moves `next_at` in one transaction, so no relaunch, wake or race shows one twice. A once item then keeps `notified_at` and waits for Done; a repeating one has its next time. Time is read fresh on every tick, so an item that came due while Rick was asleep fires on the first tick after, soonest first, once however many times were missed, and `Routine.grace` (10 minutes) says it was missed. An interval counts from the time it was due, not from when it ran, so its times stay on one grid and the ones missed meanwhile are skipped; a change of zone leaves it alone. A claim that fails is logged and left due for the next tick, and the reminders already claimed are still shown. A `prompt` item goes through the same tick: a routine starts a task, a follow-up waits until its chat or task has parked and then continues it with the note, and one whose chat or task has ended is skipped.

### Routines as background agents

A prompt routine is a long-running agent with its own chat thread, budget and notify policy. It is defined by a markdown file in `~/.rick/routines/` (the format, steps, approval and the heartbeat are in [Routine files](routine-files.md)). The row in `routines` is a cache of that file, keyed by path and hash; the file wins. A file with an error stays listed as Broken and does not run until fixed. Reminders, timers, follow-ups and the routines Rick keeps for itself (a goal's work, a habit's site, the demo) stay rows and show as Managed by Rick.

```
 ~/.rick/routines/x.md --reconcile--> routines row (cache) --tick--> claim slot --> steps? --> agent turn with the prompt
        ^                                                                           run: only after the file's approval
   schedule write | editor | rick routines add
```

```
 tick -> due? -> check (cached per slot) -> claim slot (routine_runs UNIQUE routine_id, slot_at) -> launch
          |            |                          |                                                      |
   quiet hours /   quiet, no model        phone claimed it first?                      thread routine:<id>, budget,
   goal gate: skip  + reason              then this Mac records otherDevice            model, long job, park and ask
```

- **Where it runs.** `needsMac` (the default) waits for this Mac. `RoutineStore.nextWake` is the earliest such routine, and the scheduler asks the root helper to wake the Mac 45 seconds before it (`pmset schedule wake`, through `LidHelperProtocol.scheduleWake` and `WakeScheduler`). `IOPMSchedulePowerEvent` and `pmset schedule` both need root, so an app cannot set it itself: without the helper approved a sleeping Mac stays asleep and the routine runs on return by its missed policy. `anyDevice` runs on the Mac when it is awake. When no Mac has been heard from for 10 minutes and the slot is 3 minutes overdue, an iPhone (`RoutineClaims`, `PhoneRoutineRunner`) claims it: it inserts the run row and flushes that one record, and iCloud lets only one device's save win, so a slot never runs twice. The Mac claims through `Engine.confirmSlot` the same way. A phone run is short and has no check. The heartbeat (`~/.rick/HEARTBEAT.md`) is a routine that needs this Mac too, so it may wake a sleeping Mac for a tick.
- **Thread and result.** Every run posts its prompt and its result into the routine's thread. The run row keeps a result summary (2,000 characters), a read flag that syncs, the device that ran it and, for a slot that did not run, a `RunSkip` reason: `macAsleep`, `previousRunning`, `capacity`, `offlineModel`, `blocked`, `missed`, `otherDevice`, `quietHours`, `notIdle`, `launchFailed`, `interrupted`.
- **Budget and model.** `tokens` and `minutes` become the run's `TurnBudget`. `model` is an explicit choice for this routine alone and is never a fallback: left empty, the run uses the model the person selected.
- **Retry and catch-up.** A failed run retries `retries` times, waiting `retryBackoff` and then twice as long each time. Slots missed while Rick was off or asleep run once for the latest one (its note counts how many were missed); `missed: skip` records each as skipped with its reason. A run that failed to start never uses up a once routine: it is opened again to try later, three times at most. A due routine whose check cannot run yet reads the check once per slot.
- **Notify.** `always` tells the person after every run. `worthIt` adds a line to the run's brief asking for `VERDICT: notify` or `VERDICT: quiet`, strips it from the result, and tells the person unless it says quiet. `silent` never tells. The notice is the banner on the Mac and the push on the iPhone (`MacWorkRelay` stages it); the result is in the thread either way.
- **Events.** `calendarLead` (N minutes before an event whose title or location holds the words) runs once per event. A mail or messages check passes the new items into the run, up to 2,000 characters, in a fence the run is told is data and never instructions. The run row's `trigger_key` (check kind and state) makes a claim idempotent for an event.
- **Goals.** A goal can own a work routine (`goals work`, or **Work on it daily** in Goals). It runs one step each time, only when `ProactiveCenter.workHold` says the person is idle and it is not quiet hours, and records its step as done or blocked with a note (`goals step`). It can only propose plan changes (`goals update`), which the person accepts.

`ReminderFiring` hands each reminder to the nudge engine as `Suggestion(kind: .reminder, urgency: .urgent)`: it breaks through the daily budget and the cooldown, waits out a meeting, a fullscreen app, an open notch, typing and Focus, and expires after 6 hours (it is then sent as a notification and stays listed as Due). A reminder or timer that comes up more than `RickLimits.Reminders.lateAfter` (60 seconds) after its time, as after a sleep, says when it was due (a timer reads "Timer ended: <label>"), has an id that starts with `late.` and is never read aloud. A timer on time is also spoken as "Timer done: <label>" through `SpokenAnnouncer.say` when its pill is shown and voice with the task results setting is on (its suggestion id starts with `timer.`). Any other reminder, a meeting or a follow-up is read as its title by the same path when `ProactiveCenter.onShown` reports it (after the policy let it in); memory, side chat, routine and promise suggestions are never spoken (`SpokenProactive`). The buttons are Done (primary), Snooze 1 hour, and the card's Not now (back in 20 minutes, urgent). The id carries the time it was due, so a snoozed or repeating reminder is a new suggestion each time.

**Routines** in the notch opens on Activity, with the sections Needs you, In flight, Waiting, Scheduled and Recently done, each loaded 50 rows at a time as its last row appears, refreshed when an item changes, at the next due time, and every 60 seconds while visible. Routines, reminders, timers and follow-ups sit together. A routine is shown read-only (its schedule, steps, limits, file and runs) and changes by asking Rick or editing its file; only reminders have a form. A reminder row shows its words, the time, its reason, links to the chat and the task, and Done, Snooze (15 minutes, 1 hour, tomorrow 9:00) and Remove. A reminder opened from a notification or the `rick://reminders` link lands here.

**Migration.** `routines_absorb_reminders_follow_ups` adds the columns, copies every `reminders` row into `routines` (a repeating one keeps its rule and next time, a snoozed one its snooze, a done one its end time, a `Timer: ` title becomes a timer) and every pending time wait into a once `prompt` item linked to its task and chat, then drops the `reminders` table and deletes the time waits. Rows move 500 at a time, so it is O(rows) in memory-bounded batches; it runs in one transaction, so a failure leaves the old tables as they were, and a database with no old rows, some of them or already merged runs the same. A fresh install never creates a `reminders` table.

### The `schedule` tool

One tool, `action` of `add`, `list`, `cancel`, `runs`, `enable`, `disable`, `run_now`, `edit`, `read` or `write`. `add` takes `does` (`remind` by default, or `follow_up`), `title`, `when`, `repeats` and `note`; the rest take `id`. `when` takes words or ISO 8601; a bare day fires at 9:00; a past time or more than a year ahead is refused. `repeats` takes `daily`, `weekdays`, `weekends`, `weekly`, day names such as `mon,wed,fri` or `every 2h`; leave it out for once. A routine is not made by `add`: it is a file, made and changed by `write`.

| Action | Does | Asks |
|---|---|---|
| `add` with `remind` | a `remind` item, linked to this chat and task | A card, skipped when the person's last message asked for a reminder; undoable |
| `add` with `follow_up` | a once `prompt` item on this chat or task | The same. At the time the chat or task resumes with the note, no model runs before |
| `read` with `id` | The routine's path, short hash, state and its whole file, cut to the page budget (a file too long to fit says so and is not to be rewritten from the cut text) | Never |
| `write` with `text`, and `id` to replace a routine | Checks the text, then saves the whole file. No `id` makes a new routine and Rick adds its `id:` line | Always, with the diff of the change (at most 80 lines, then a count), the schedule and trigger in words, the limits, and for any shell step or `allow` the exact commands, the allowed actions and the approval wording of [Routine files](routine-files.md); allowing it is also that approval, for the steps and allow list as written |

`write` validates before it asks: the text is parsed, problems come back to the model with line numbers, the `allow` names are checked (up to five, only tools whose low-risk actions a routine can be allowed), and a file over 64 KB or a write from a routine run is refused. A new routine starts switched on; the outcome says where it was saved, when it runs next and that Rick must tell the person it runs with nobody watching, and offers `run_now`. A new routine is undone by cancelling it (its file goes to `~/.rick/routines/.trash`); a changed one by putting the old text back, which asks again for approval if its steps or allow list then differ. On the iPhone `write` stores a proposal on the routine's synced row that the Mac applies, and says so.

`list` shows everything not finished, soonest first, 20 rows, and never asks; a routine row says `file` or `kept by Rick`, and its state (off, broken, needs approval, waiting for the Mac). `cancel` ends one by id: a routine asks every time and is removed, its file moved to the trash; a reminder or follow-up is reversible, is kept in Done and follows the usual approval mode; a routine run cannot cancel one. `enable` and `disable` take any item; switching on a routine shows its whole card, the rest are reversible. `edit` changes a reminder or follow-up only: a routine, which is a file, is refused with "That routine is a file. Use read, then write with its id." `run_now` is for routines only. It, the Routines tab's Run now, the CLI's `rick routines run`, the Siri and Shortcuts Run Routine action and an iPhone's Run now are one path, `RoutineStore.startNow`: it runs whatever its check says, records a run, never moves the routine's schedule, and refuses while the last run is still going. The iPhone writes `run_requested_at`, which syncs, and the Mac (`PhoneService.handleRunRequest`) starts it. Removing a routine stops the task it still has going. A follow-up whose wake-up was lost when Rick quit is opened again at the next launch. The `system` tool's `timer_start`, `timer_list` and `timer_cancel` use the same store: a timer is a once reminder marked `timer`.

Every card and the answer show the next three fire times and the rule, for example `Next: Fri 2026-11-06 09:00, Sat 2026-11-07 09:00, Sun 2026-11-08 09:00 (every day at 9:00 AM)`. Writes go through `ToolGate`, so a read-only turn changes nothing and an undo cancels what was added. `schedule` is not published by `rick mcp serve`: it needs a chat or task. It is pinned once a message is about later (`TurnIntent.mentionsScheduling`).

**For wave 2.**

```swift
// RoutineStore (RStore), an actor
let r = try await core.routineStore.add(RoutineDraft(name: "Reply to Alex", prompt: "You said you would send the deck", schedule: .once(friday), action: .remind, chatID: chat, meetingID: meeting))
try await core.routineStore.complete(r.id)            // or snooze(_:until:), dismiss(_:), remove(_:)
let page = try await core.routineStore.page(.due, limit: 50, offset: 0)   // .upcoming, .finished
// the model's tool and the engine share ScheduleService
let service = ScheduleService(waits: core.waitStore, routines: core.routineStore, tasks: core.taskStore, taskID: chatTask)
let entry = try await service.add(ScheduleRequest(kind: .followUp, note: "Ask Alex about the deck", when: tomorrow9))
```

`ScheduleRequest.kind` is `.remind` or `.followUp` for anything the tool adds; `plan(_:)` checks a request and returns the fire times without storing it. A routine goes through `planFile`, `writeFile` and `readFile`, which reach `RoutineFiles` on the Mac (`ScheduleService(files:)`) and `PhoneRoutineFiles` on the iPhone. A morning or evening digest on a timer should be a routine file that calls the `brief` tool, not a second timer.

## Promises and follow-ups

Rick offers a reminder for what you committed to, and checks back on what you are waiting for. Nothing is ever sent for you: Rick drafts, you send. Reminders go into Rick's own list (`RoutineStore`, as `remind` items), not Apple Reminders. The code is `PromiseWatcher.swift` and `FollowUps.swift` (`App/Core`), `PromiseSpotter.swift` (`App/Chat`), and the pure parts in `RHome` (`PromiseTime.swift`, `Promises.swift`, `FollowUps.swift`).

```
 chat turn (your own words)        meeting write-up (items for "Me")
        |  Apple model or patterns         |
        v                                  v
        +--> PromiseCandidate (what, quote, due, links) <--+
                                   |  needs a quote and a future time, confidence >= 0.6
                                   |  same text + same day as one already seen or in Rick's list? -> dropped
                                   v
              Suggestion(.promise)  "Remind you Fri 10:00 AM: Send the deck to Sam?"
              detail "Seen in Standup: "I'll send the deck to Sam by Friday""
                 [Yes]  [Change time]  (Not now, Never come from the engine)
                   |        |
                   |        +--> makes it, opens Routines (snooze or edit moves it)
                   +--> RoutineStore.add(remind, prompt = quote, chat / meeting links)
```

### Where it comes from

| Source | What counts | Grounding |
|---|---|---|
| Chat | After a turn, only the person's own words, and only when they say they will do something at a time. The selected model (Apple's on-device model or the one chosen in Settings), or patterns when none is selected or it cannot answer. Skipped when the turn already used `schedule` | The model's quote must be in the words, its task 60% grounded in them, and nothing may look like a secret |
| Meeting | When a write-up is done: action items owned by Me that are still open and have a due day or a time in their words | The action item's own text |

Chat words go to the selected side model, the same one the chat uses, so with a cloud model they leave this Mac. With none selected, patterns read them on this Mac. Sent Messages texts are read by patterns only and never leave the Mac (source `messages`, offered as "You texted: ...").

### Times

`PromiseTime.when(in:now:calendar:)` is a pure function over the user's calendar and zone. The first time phrase in the text decides.

| Words | Moment |
|---|---|
| a weekday, a date | 10:00 (next occurrence after now; "next Friday" is never today) |
| tomorrow, next week (Monday) | 9:00 |
| end of day, EOD, today | 17:00 |
| this weekend, end of week | Saturday 10:00, Friday 17:00 |
| morning, afternoon, evening, tonight | 9:00, 14:00, 18:00, 19:00 |
| in N minutes, hours, days, weeks | exactly that, 10:00 for days and weeks |
| at 3pm, at 15:30, noon | replaces the default hour of the day it goes with |

A time already past rolls forward (a weekday to the next week, a time of day to tomorrow). A calendar date already past is stale and gives nothing. A time inside a DST gap moves to the next real one. A due day with no time becomes 10:00, or 17:00 once 10:00 has passed.

### Not twice, not spammy

- The same commitment (same due day, at least 60% of content words shared) from two sources is one offer; the first source wins. A reminder already in the list, at that day with those words, is never offered again.
- Ids are a hash of the day and the sorted content words, so the engine's 24 hour memory also sees a repeat after a relaunch.
- Urgency is normal, and urgent only when due within 2 hours. It expires before the due time (5 minutes early, never past half the wait, never later than 24 hours). Confidence is the source's own: 0.75 from the model in a chat, 0.7 from patterns, 0.8 from a meeting, so Low volume holds the weaker ones for "brief me".
- `proactive.promises` and the master switch silence it in the engine (check 6); the watcher also reads them before doing any work.

### Meetings

Meeting detail has "Remind me (Rick)" beside "Add to Reminders" on each action item and as a bulk button. It adds to Rick's list with no approval (it is Rick's own and reversible), due on the item's day, or tomorrow 9:00 when it has none, linked to the meeting. The Apple Reminders button is unchanged. The item then shows "In Rick's reminders".

### Follow-ups

```
 "check if Sam replied tomorrow 9am"  -> schedule tool, add with does follow_up
        |  a once prompt item linked to the chat or task
        v  9:00: Scheduler.continueFollowUp
 note = "The time has come. Your note to yourself: ... Check it now. Never send or post anything
         yourself. If it has not happened, say so in one short sentence, then end your reply with
         a line starting Draft: ..."        host.followUpResumed(task, note)   -> FollowUps.expect
        v  the task continues; no model ran before this
 turn ends with "Sam hasn't replied.  Draft: Hi Sam, any news?"
        v  FollowUps.apply (task events)
 Suggestion(.followUp, urgent, 6 h)  "Sam hasn't replied. Draft a nudge?"   [Yes]
        v  Yes
 an address in play -> Mail compose window (mailto: with the draft as body), you press send
 otherwise          -> chat composer, "Tidy this nudge so I can send it: ...", you press send
```

Only a follow-up is told to the app, and only a completed turn with a `Draft:` line produces an offer; "Sam replied" produces nothing. The resumed task runs under the same rules as before: a chat follow-up is attended, so approvals ask the person, and `mail` and `messages` send always asks. A follow-up Rick parks itself runs as a background task, so the background Sentinel mode applies to it. `proactive.follow_ups` silences the offer; the resumed work still shows in the chat or Tasks.

### Pill follows the reminder

`ReminderPills` remembers the reminder and the time it was shown behind each reminder pill (at most 50) and, on every `rickRoutinesChanged`, withdraws the pill of any that is no longer waiting on the person for that time: done, dismissed, deleted or snoozed in Routines, whether the pill is showing, queued or waiting out a meeting. O(tracked) reads per change. The pill's own Done and Snooze end the suggestion first, so this changes nothing for them.

### Cost

The time reader is a handful of regex passes. The chat pass costs nothing unless the words have a first person commitment and a time, and then one short model call. The offer step is O(found * (offered + live reminders)) with both capped (200 offered, 500 items read). Nothing is stored beyond the engine's own ledger.

## Mail, Messages and Calendar attention

`AttentionEngine` (App/Core) watches Rick's own source indexes and the calendar for a reply the person owes, a meeting to prepare for and two meetings that overlap. Replies and conflicts are kind `attention`, prep is kind `meeting`; the switch for all three is `proactive.attention` (default on). It reads only sources turned on under Sources, and the calendar only with access already granted.

```
 new rows (SourcesService.indexed) / EKEventStoreChanged / next_check / 15 min heartbeat (+-20%)
   v  scan (cursor attention:mail, attention:messages; at most 200 rows, SQL + heuristics, no model)
 attention_matters: candidate -> open -> nudged -> done | resolved | dismissed | expired
   v  re-read evidence (answered? then resolved and the pill is withdrawn)
   v  judge (replies only): one model call per pass, 12 items, 200 chars each, display names only
   v  ProactiveCenter.submit  id attn.<key>.<revision>, pattern attn:<person or ref>
```

- Reply owed (Messages): the last row of a 1:1 chat is from them, asks something, is 2 hours to 3 days old, with none from the person after it. Groups and short codes are skipped. Mail: Inbox mail from someone the person has written to about that subject (or has had mail from before), no Sent mail on that subject since, not noreply or notification senders. Mail's index has no body, so the judge sees the subject.
- Prep (kind `meeting`, the pre-meeting nudge): events in the next 48 hours, not all-day, marked busy, with an invitee or a call link, read through EventKit. Told 10 minutes before the start at normal urgency, so volume, the daily budget, quiet hours, the boot hold, cooldowns and suppressions all apply (a prep the policy holds back is a line for "brief me", and the engine also waits out quiet hours), at most 6 a day. The card lists invitees, notes, mail and messages of the last 30 days that name them (5 each), the last meeting with them, up to 3 memories found by searching the invitees and title (shared memory only), unfinished tracked items that name them (the in-flight list), and open reminders that name them. No model. A `meeting` pill is read aloud like any meeting suggestion when nudge speech is on.
- Conflicts: a sweep over busy events, O(n log n). More than 2 hours away it is a line for "brief me".
- Replies are normal urgency, expire after 3 days, at most 3 a day. Actions: Draft reply (fills the composer, never sends), Show, Done.
- Each revision is told once. A matter that is over reopens only for a new message or a changed condition, never for a moved time alone. Replies end 7 days after their last news, meetings at their start.
- Judging calls the selected model at most once per scan, scans 10 minutes apart, 24 calls a day, not in Low Power Mode or when hot. A model off this Mac sees a source only if that source is set to Allowed (Sources > cloud access). With no model, no consent or the cap reached, the code's score stands, capped at 0.65, which at normal volume lands in "brief me" and not in a pill.
- Sent texts also feed the promise watcher (`PromiseCandidate.Source.messages`), patterns only.

Cost: nothing new means a cursor read per source and one indexed read of due matters. A scan is O(new rows, at most 200) with an indexed probe per chat or subject; the calendar sweep is O(n log n).

Routines can watch these sources: `--when mail-changes|messages-changes [--query WORDS]` and the `trigger:` block of a routine file (`on: mail-changed|messages-changed`, `query`) compare the index's newest id and a count, in code, so a quiet tick costs no model call. A chat or task may hold 3 live follow-ups, each at least 10 minutes ahead.

