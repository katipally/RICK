## Nudge engine

One owner decides every unprompted thing Rick says: `ProactiveCenter` (`Packages/RickKit/Sources/RHome/ProactiveCenter.swift`), judged by the pure `ProactivePolicy` (`ProactivePolicy.swift`). Producers submit a `Suggestion` and never show anything themselves. The notch and the notification fallback only draw what the center holds. `RickCore.proactive` is the one instance.

```
 producer (reminder, promise, follow-up, memory, side chat, watch, attention)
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
                     fullscreen/Focus appears -> pill parked,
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
| 16 | Fullscreen, Focus, notch open, or dictation or a reply running | briefOnly (the suppression) |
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

The threshold climbs by up to 0.15 as the day's budget fills, so the last nudge of a day must be a better one. The budget is per calendar day. Base cooldowns: reminder 10 min, promise, follow-up, side chat, watch, attention and other 30 min, memory 45 min. After 2 dismissals in a row of a kind, each further dismissal doubles that kind's cooldown, up to a day; an accepted suggestion ends the streak, and a streak older than 3 days is forgotten. Quiet days produce nothing: nothing submitted, or nothing above the threshold, shows no pill, no badge and no notification.

**Suppressions** (`ProactiveSuppression`): a fullscreen app (`NSApp.currentSystemPresentationOptions`), a notch panel open, talking to Rick (dictation, or a reply running; typing in the composer needs the notch open, so it is covered by the open panel), and a macOS Focus (`INFocusStatusCenter`, read only after the person allowed it; it is asked for when "Stay quiet during a Focus" is turned on, never unprompted, and macOS reports nothing otherwise, so Focus then counts as off). Non-urgent items blocked by one go to the held list, because by the next calm moment they are no longer timely. Urgent items are queued, not dropped: they wait at the front and show at the first allowed moment (checked every 15 seconds and whenever the notch opens or closes), unless they expire first, so a producer should give an urgent item an expiry. A pill already up when a fullscreen app or Focus begins is parked and returns when it ends. An open notch or typing does not take back a pill the person is already looking at. Quiet hours are softer than these: urgent items pass them. On the iPhone the same hours also hold the alerts it raises itself (reminders and timers coming due, finished tasks and watch results, replies from an on-device turn) until the window ends; a reply to something asked in the last 5 minutes and a request waiting on your OK are not held.

**Surfaces.** A closed notch floats the compact pill (the kind's icon, the title, "+N" for the queue, and a cross that means Not now). Tapping it opens the panel on Chat with the card in the pill's slot: title, detail or sections of rows, the producer's buttons, then Hide, Not now and Never for this, and "N more waiting". The card scrolls inside the room the canvas leaves, so the buttons stay on screen. A hover-opened panel does not expand a waiting suggestion; the pill returns when it closes. Where no pill can float (dictation holding the pill, or another display's panel open) the notch pulses with a sparkle badge, and the badge or handle opens the card. When the decision says notify and macOS notifications are already allowed (the engine never asks for permission), the `suggestion` category posts a banner with Yes (the primary action) and Not now; a tap opens the card. A card is generic: `Suggestion.card` is `SuggestionCard(sections:)`, each section holding rows with their own actions, so any producer can reuse it.

**Settings.** Settings, General, Proactive (the sources, Focus and blocked suggestions under its Advanced). Everything is one `proactive` object in `~/.rick/settings.json`:

| Key | Default |
|---|---|
| `proactive.enabled` | true. The master switch: off clears what waits, cancels banners and silences all of it |
| `proactive.volume` | `normal` (`off`, `low`, `normal`, `high`) |
| `proactive.reminders`, `promises`, `follow_ups`, `side_chats`, `watching`, `attention` | true. `watching` covers updates from watches; `attention` the Mail, Messages and Calendar scan. An older `routines` key is dropped |
| `proactive.quiet_hours`, `quiet_start_minute`, `quiet_end_minute` | false, 1320, 480 |
| `proactive.respect_focus` | true |

Stop Everything calls `clearPending()`: pills, parked and waiting items and their banners go, and nothing is blocked or counted as a dismissal. A reminder you set is never cleared by it, and neither the master switch nor `proactive.reminders` silences one: with them off it arrives as a notification, and one that expires unseen is notified too. The master switch also clears the held list, except reminders. Old `brief`, `morning_brief` and `evening_brief` keys in `settings.json` are ignored and dropped on the next save, and `~/.rick/proactive/briefs.json` is no longer read or written. It governs the nudge engine; task notifications and memory suggestions keep their own switches.

**State** is under `~/.rick/proactive`, so Delete All Data removes it: `state.json` holds the declined set (Never entries, snoozes), the delivered ledger (7 days), dismissal streaks, last shown times and today's count; `history.jsonl` is the tuning log, capped at 500 lines. Each line is a decision (`silent`, `briefOnly`, `deferred`, `pill`, `pillAndNotification`, with its reason) or an answer (`accepted:<action>`, `chosen:<action>`, `dismissed:<action>`, `notNow`, `never`, `ignored`, `expired`, `withdrawn`, `cleared`), with the kind, urgency, confidence and the title cut to 80 characters, and never the detail. Delete All Data removes it. Settings has a reset for Never entries under Blocked suggestions.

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

## Suggestions from chats, memory and watches

Three suggestions come from outside the nudge producers above. Each is an ordinary `Suggestion` and goes through `ProactiveCenter.submit` and the decision order in the table, so the volume, budget, quiet hours and suppressions apply to it.

| Suggestion | Id | Kind, urgency, confidence | Yes does | Notes |
|---|---|---|---|---|
| Side chat offer | `side-chat.<chat id>` | side chat, low, 0.6 | **Move** starts a side chat with a brief made from the lines about the topic, and leaves a link in the chat | Offered once per chat, expires in 24 h. Rated 0.6 and low, so the policy keeps it out of the pill and it waits in the held list for "brief me". Follows `proactive.side_chats` |
| Watch update | `watch-<watch id>-<matter>` | watch, urgent for needs attention or blocked (audience needs you), else normal (fyi) | No buttons of its own; it links the run's task | Only from a watch run that reported something other than no change, once per matter, and at most 3, 6 or 12 a day by volume (none when it is Off). Follows `proactive.watching`. On the iPhone it arrives through the notice path when Suggestions is on in Connections > iPhone |
| Learned notice | `memory-learned-<hour>` | memory, low, 0.95 | **Review** opens Memory. **Undo** reverts that hour's learned facts and lessons | One notice per hour, refreshed in place as more is learned. Undo also stops those facts being offered again, and refreshes Recent changes. |

**Side chat offer.** After a turn in a main chat, `SideChatOffer` looks once. It offers when the chat ran three or more background tasks, or when at least two of the message's longest distinct words (up to three, five letters or more) also turn up in another chat from the last 14 days that was last active on another day. A side chat itself is never offered.

**Watch update.** `WatchDelivery` decides in code: no ping for no change; the matter is the one the run reported, else SHA-256 of the summary in lower case with single spaces, and a matter equal to the last one sent stays quiet. Quiet hours and waiting while you type, talk or have the notch open are left to the center. The day's count is read from the center's history (`~/.rick/proactive/history.jsonl`), so a relaunch keeps it.

**Learned notice.** Facts Rick saves on its own, and lessons it keeps from corrections, are announced through one notice per hour (`MemorySuggester.announce`). The notice is `Learned: <fact>` for one item or `Learned N things` with each item as a line.

## Brief on demand

Rick does not post a morning or evening brief by itself. "Brief me" calls the `brief` tool (`Packages/RickKit/Sources/RTools/BriefTool.swift`), which uses `BriefBuilder` (`Packages/RickKit/Sources/RHome/DailyBrief.swift`) to build the same card in code with no model and hands its rows to the model as text. The app reads the real stores in `App/Core/BriefReads.swift`. Morning is picked before 18:00 and evening from then on, or the person says which.

```
 "brief me"  ->  brief tool (confirm first when the turn leaves this Mac)
        v
 BriefBuilder.gather   (the only async part, each source answers [] on failure)
  calendar, reminders, tasks, follow-ups
        |
        v
 BriefBuilder.build(gathered, queued: center.takeBriefQueue())     pure
        v
 rows as text, 5 per section then "+N more"; nothing to show says so
```

**Rick noticed** is the held list: non-urgent suggestions the engine judged not worth a pill (below the volume's bar, fyi, quiet hours, a suppression, cooldown, budget) and pills nobody answered for 10 minutes. Reading a brief takes them, so each shows once. The list holds at most 20 and drops anything older than 24 hours or past its own expiry. A held item keeps its words but not its buttons. On a cloud model the list is neither read nor taken, and the brief notes that it was left out.

## Tools and scheduling

Rick sets things for later with these model tools. They live in `RToolsCore` and `REngine` and are covered by `RToolsTests`, `RStoreTests` and `REngineTests`.

```
 schedule --> ScheduleService --> AgendaStore (agenda table, one row per item, told apart by kind) --> Scheduler tick --> fire
 watch    --> WatchTool ------/       reminder, timer -> host.fireReminders (a notice)
                                      followUp        -> the chat or task it continues
                                      watch           -> check in code -> a watch run (a task) -> watch_report
 wait_until --> WaitStore  (a file, a page or a process: a condition, not a time)
```

### One list: the agenda

Reminders, timers, follow-ups and watches are rows of one table, `agenda` in the main database (`rick.sqlite`), and every claimed run of an item is a row of `agenda_runs`.

| Field | Meaning |
|---|---|
| `kind` | `reminder`, `timer` (a once reminder read aloud when it ends; `timer_start` of the `system` tool makes one), `followUp` or `watch` |
| `title`, `note` | A reminder's words and reason, a follow-up's note, a watch's name and instructions |
| `cadence_json` | `once`, `every` (seconds) or `daily` (hour, minute, weekdays) (`Cadence`) |
| `zone` | An IANA time zone, or empty to follow the device |
| `active_start`, `active_end` | A watch's active hours, minutes after local midnight; the window may wrap past midnight. A slot outside it moves to the next start |
| `check_json`, `check_state` | A watch's code check (`page`, `file` or `none`) and the last fingerprint it saw |
| `status` | `open`, `paused`, `snoozed`, `done`, `dismissed`. A repeating item stays open |
| `next_at`, `notified_at`, `completed_at` | When it next fires; when a reminder was last shown and is still waiting on the person; when it ended |
| `chat_id`, `task_id` | What it links back to (for a watch, its latest run's task) |
| `outcome`, `outcome_note`, `outcome_at`, `matter` | A watch's last outcome (no change, progress, done, blocked, needs attention), its summary, and the last matter that pinged |
| `cost_usd` | What a watch's runs have cost so far |

At most 2,000 items are live and at most 50 of them are watches; each watch keeps its newest 50 runs. A partial index on `next_at` covers the due read, so a tick is O(log n + due). Completing a repeating reminder moves it to its next time instead of ending it. Every change posts `rickScheduleChanged` (the scheduler and the iPhone's local notifications plan again) and `rickAgendaChanged` (lists on screen refresh). Items sync to the iPhone as `Agenda` records.

**Firing.** The scheduler (`REngine/Scheduler.swift`) is the only timer. It sleeps until the earliest item or wait is due and wakes early on any schedule change, wake, or clock or zone change. Each tick surfaces every due reminder and timer, a page at a time, and hands them together to `EngineHost.fireReminders` (the app sets it to `ReminderFiring.fire`). Claiming inserts the run row for that slot, which is unique on item, slot and attempt, so no relaunch, wake or race shows one twice. A once item then keeps `notified_at` and waits for Done; a repeating one has its next time. Time is read fresh on every tick, so an item that came due while Rick was off or asleep fires once on the first tick after, soonest first, and its next time comes from now. A follow-up waits until its chat or task has parked and then continues it with the note; one whose chat or task has ended is closed. With the root helper approved, `WakeScheduler` asks it to wake the Mac just before the next item (`pmset schedule wake`); without it a sleeping Mac stays asleep and a missed slot runs once on return.

**Watches.** A watch slot runs unless something holds it: with the model offline or every slot busy (watch runs, background tasks and crew helpers share **Working at once**, and at most 3 watch runs go at once) it stays due; quiet hours, a run still going, active hours, the spending limit (80 percent of `spend_monthly_cap`, recorded as "Paused: monthly spending limit") or an unchanged check use the slot up without a model call. Otherwise the run is recorded, then started as an unattended task with `TurnSource.watch` on its own thread (`watch:<id>`), charged to that watch. It has `watch_report` and no `memory`, `schedule`, `watch`, `task`, `ask_user` or self control tools, and approvals are declined. When it ends, its report is recorded with its cost and handed to `WatchDelivery` (see above); a run with no report is recorded `blocked` with "Ended without a report". A run left `claimed` or `running` by a crash is marked `crashed` and tried once more as attempt 1, and never again.

`ReminderFiring` hands each reminder to the nudge engine as `Suggestion(kind: .reminder, urgency: .urgent)`: it breaks through the daily budget and the cooldown, waits out a fullscreen app, an open notch, typing and Focus, and expires after 6 hours (it is then sent as a notification and stays listed as due). A reminder or timer that comes up more than `RickLimits.Reminders.lateAfter` (60 seconds) after its time, as after a sleep, says when it was due (a timer reads "Timer ended: <label>"), has an id that starts with `late.` and is never read aloud. A timer on time is also spoken as "Timer done: <label>" through `SpokenAnnouncer.say` when its pill is shown and voice with the task results setting is on (its suggestion id starts with `timer.`). Any other reminder or a follow-up is read as its title by the same path when `ProactiveCenter.onShown` reports it (after the policy let it in); memory, side chat, watch, attention and promise suggestions are never spoken (`SpokenProactive`). The buttons are Done (primary), Snooze 1 hour, and the card's Not now (back in 20 minutes, urgent). The id carries the time it was due, so a snoozed or repeating reminder is a new suggestion each time. When the iPhone receives the same reminder from the Mac, it drops its own local notification for it.

**Activity** in the notch (`rick://activity`) shows Needs you (approvals, questions and reminders that came due, with Done), In flight, Watching (each watch with its schedule, last outcome and note, next run or Paused, cost so far, and Pause, Resume, Open chat and Delete), Waiting (parked tasks), Scheduled and Recently done. Each section hides while empty. A reminder row shows its words, the time, its reason, links to the chat and the task, and Done, Snooze and Remove, with an edit form in place. **Add a reminder** opens the chat with "Remind me " in the composer. A reminder opened from a notification or the `rick://reminders` link lands here.

**Migration.** `agenda_v1` creates the two tables and copies what was live in the older `routines` table: reminders and timers as they were, prompt items linked to a task as follow-ups, and other prompt items as paused watches with their prompt as the note (cron schedules become a daily time, noted "Was a routine file schedule: ..."). Items tied to a goal are dropped. It then removes the old tables and their pending sync rows, and logs how many rows of each kind moved. It reads what exists, so a fresh database and an old one run the same.

### The `schedule` tool

One tool, `action` of `add`, `list`, `cancel` or `edit`. `add` takes `does` (`remind` by default, or `follow_up`), `title`, `when`, `repeats` (`daily`, `weekdays`, `weekly` with `days`, or `interval` with `every`, such as `30m`, `2h` or `1d`) and `note`; the rest take `id`. `when` takes words or ISO 8601; a bare day fires at 9:00; a past time or more than a year ahead is refused. Leave `repeats` out for once.

| Action | Does | Asks |
|---|---|---|
| `add` with `remind` | a `reminder` item, linked to this chat and task | A card, skipped when the person's last message asked for a reminder; undoable |
| `add` with `follow_up` | a once `followUp` item on this chat or task, at least 10 minutes ahead and at most 3 per task | The same. At the time the chat or task resumes with the note, no model runs before |

`list` shows everything not finished, soonest first, and never asks. `cancel` ends one by id; it is reversible, is kept in Recently done and follows the usual approval mode. `edit` changes a reminder or follow-up. The `system` tool's `timer_start`, `timer_list` and `timer_cancel` use the same store. A follow-up whose wake-up was lost when Rick quit is opened again at the next launch. On the iPhone the same tool runs against the iPhone's copy of the agenda (`PhoneScheduler`), without follow-ups.

Every card and the answer show the next three fire times and the rule, for example `Next: Fri 2026-11-06 09:00, Sat 2026-11-07 09:00, Sun 2026-11-08 09:00 (every day at 9:00 AM)`. Writes go through `ToolGate`, so a read-only turn changes nothing and an undo cancels what was added. `schedule` is not published by `rick mcp serve`: it needs a chat or task. It is pinned once a message is about later (`TurnIntent.mentionsScheduling`).

### The `watch` tool

`action` of `add`, `list`, `pause`, `resume` or `delete`. `add` takes `title`, `instructions`, either `every_minutes` (15 at least) or `daily_at` with optional `days`, optional `active_from` and `active_until`, and optional `check_url` or `check_file` (the iPhone offers no `check_file`). It asks with a card that shows the title, the schedule in words and the check. `pause`, `resume` and `delete` take `id`. A watch run reports with `watch_report` (`outcome` of `no_change`, `progress`, `done`, `blocked` or `needs_attention`, a `summary`, and an optional `matter` key that says when two reports are the same news).

```swift
// AgendaStore (RStore), an actor
let item = try await core.agendaStore.add(AgendaDraft(kind: .reminder, title: "Reply to Alex", note: "You said you would send the deck", cadence: .once(friday), chatID: chat), now: .now)
_ = try await core.agendaStore.complete(item.id, at: .now)     // or snooze(_:until:now:), setStatus(_:_:now:), remove(_:)
let due = try await core.agendaStore.due(at: .now, limit: 50)
// the model's tool and the engine share ScheduleService
let service = ScheduleService(waits: core.waitStore, agenda: core.agendaStore, tasks: core.taskStore, taskID: chatTask)
let entry = try await service.add(ScheduleRequest(kind: .followUp, note: "Ask Alex about the deck", when: tomorrow9))
```

`ScheduleRequest.kind` is `.remind` or `.followUp`; `plan(_:)` checks a request and returns the fire times without storing it.

## Promises and follow-ups

Rick offers a reminder for what you committed to, and checks back on what you are waiting for. Nothing is ever sent for you: Rick drafts, you send. Reminders go into Rick's own list (`AgendaStore`, as reminders), not Apple Reminders. The code is `PromiseWatcher.swift` and `FollowUps.swift` (`App/Core`), `PromiseSpotter.swift` (`App/Chat`), and the pure parts in `RHome` (`PromiseTime.swift`, `Promises.swift`, `FollowUps.swift`).

```
 chat turn (your own words)      sent Messages texts
        |  the model or patterns          |  patterns only
        v                                 v
        +--> PromiseCandidate (what, quote, due, links) <--+
                                   |  needs a quote and a future time, confidence >= 0.6
                                   |  same text + same day as one already seen or in Rick's list? -> dropped
                                   v
              Suggestion(.promise)  "Remind you Fri 10:00 AM: Send the deck to Sam?"
              detail "You said: "I'll send the deck to Sam by Friday""
                 [Yes]  [Change time]  (Not now, Never come from the engine)
                   |        |
                   |        +--> makes it, opens Activity (snooze or edit moves it)
                   +--> AgendaStore.add(reminder, note = quote, chat link)
```

### Where it comes from

| Source | What counts | Grounding |
|---|---|---|
| Chat | After a turn, only the person's own words, and only when they say they will do something at a time. The selected model (Apple's on-device model or the one chosen in Settings), or patterns when none is selected or it cannot answer. Skipped when the turn already used `schedule` | The model's quote must be in the words, its task 60% grounded in them, and nothing may look like a secret |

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
- Urgency is normal, and urgent only when due within 2 hours. It expires before the due time (5 minutes early, never past half the wait, never later than 24 hours). Confidence is the source's own: 0.75 from the model in a chat, 0.7 from patterns, so Low volume holds the weaker ones for "brief me".
- `proactive.promises` and the master switch silence it in the engine (check 6); the watcher also reads them before doing any work.

### Follow-ups

```
 "check if Sam replied tomorrow 9am"  -> schedule tool, add with does follow_up
        |  a once followUp item linked to the chat or task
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

`ReminderPills` remembers the reminder and the time it was shown behind each reminder pill (at most 50) and, on every `rickAgendaChanged`, withdraws the pill of any that is no longer waiting on the person for that time: done, dismissed, deleted or snoozed in Activity, whether the pill is showing, queued or waiting out a suppression. O(tracked) reads per change. The pill's own Done and Snooze end the suggestion first, so this changes nothing for them.

### Cost

The time reader is a handful of regex passes. The chat pass costs nothing unless the words have a first person commitment and a time, and then one short model call. The offer step is O(found * (offered + live reminders)) with both capped (200 offered, 500 items read). Nothing is stored beyond the engine's own ledger.

## Mail, Messages and Calendar attention

`AttentionEngine` (App/Core) watches Rick's own source indexes and the calendar for a reply the person owes, a meeting to prepare for and two meetings that overlap. All three are kind `attention`; their switch is `proactive.attention` (default on). It reads only sources turned on under Sources, and the calendar only with access already granted.

```
 new rows (SourcesService.indexed) / EKEventStoreChanged / next_check / 15 min heartbeat (+-20%)
   v  scan (cursor attention:mail, attention:messages; at most 200 rows, SQL + heuristics, no model)
 attention_matters: candidate -> open -> nudged -> done | resolved | dismissed | expired
   v  re-read evidence (answered? then resolved and the pill is withdrawn)
   v  judge (replies only): one model call per pass, 12 items, 200 chars each, display names only
   v  ProactiveCenter.submit  id attn.<key>.<revision>, pattern attn:<person or ref>
```

- Reply owed (Messages): the last row of a 1:1 chat is from them, asks something, is 2 hours to 3 days old, with none from the person after it. Groups and short codes are skipped. Mail: Inbox mail from someone the person has written to about that subject (or has had mail from before), no Sent mail on that subject since, not noreply or notification senders. Mail's index has no body, so the judge sees the subject.
- Prep (the pre-meeting nudge): events in the next 48 hours, not all-day, marked busy, with an invitee or a call link, read through EventKit. Told 10 minutes before the start at normal urgency, so volume, the daily budget, quiet hours, the boot hold, cooldowns and suppressions all apply (a prep the policy holds back is a line for "brief me", and the engine also waits out quiet hours), at most 6 a day. The card lists invitees, notes, mail and messages of the last 30 days that name them (5 each), up to 3 memories found by searching the invitees and title (shared memory only), unfinished tracked items that name them (the in-flight list), and open reminders that name them. No model. It is not read aloud.
- Conflicts: a sweep over busy events, O(n log n). More than 2 hours away it is a line for "brief me".
- Replies are normal urgency, expire after 3 days, at most 3 a day. Actions: Draft reply (fills the composer, never sends), Show, Done.
- Each revision is told once. A matter that is over reopens only for a new message or a changed condition, never for a moved time alone. Replies end 7 days after their last news, meetings at their start.
- Judging calls the selected model at most once per scan, scans 10 minutes apart, 24 calls a day, not in Low Power Mode or when hot. A model off this Mac sees a source only if that source is set to Allowed (Sources > cloud access). With no model, no consent or the cap reached, the code's score stands, capped at 0.65, which at normal volume lands in "brief me" and not in a pill.
- Sent texts also feed the promise watcher (`PromiseCandidate.Source.messages`), patterns only.

Cost: nothing new means a cursor read per source and one indexed read of due matters. A scan is O(new rows, at most 200) with an indexed probe per chat or subject; the calendar sweep is O(n log n).

A watch checks only a page or a file, never these sources. A chat or task may hold 3 live follow-ups, each at least 10 minutes ahead.

