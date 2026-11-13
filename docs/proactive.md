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

**Surfaces.** A closed notch floats the compact pill (the kind's icon, the title, "+N" for the queue, and a cross that means Not now). Tapping it opens the panel on Chat with the card in the pill's slot: title, detail or sections of rows, the producer's buttons, then Hide, Not now and Never for this, and "N more waiting". The card scrolls inside the room the canvas leaves, so the buttons stay on screen. A hover-opened panel does not expand a waiting suggestion; the pill returns when it closes. Where no pill can float (a compact fullscreen handle, or dictation holding the pill) the notch pulses with a sparkle badge, like a waiting meeting offer, and the badge or handle opens the card. When the decision says notify and macOS notifications are already allowed (the engine never asks for permission), the `suggestion` category posts a banner with Yes (the primary action) and Not now; a tap opens the card. A card is generic: `Suggestion.card` is `SuggestionCard(sections:)`, each section holding rows with their own actions, so any producer can reuse it.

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

Four suggestions come from outside the nudge producers above. Each is an ordinary `Suggestion` and goes through `ProactiveCenter.submit` and the decision order in the table, so the volume, budget, quiet hours and suppressions apply to it.

| Suggestion | Id | Kind, urgency, confidence | Yes does | Notes |
|---|---|---|---|---|
| Side chat offer | `side-chat.<chat id>` | side chat, low, 0.6 | **Move** starts a side chat with a brief made from the lines about the topic, and leaves a link in the chat | Offered once per chat, expires in 24 h. Rated 0.6 and low, so the policy keeps it out of the pill and it waits in the held list for "brief me". Follows `proactive.side_chats` |
| Habit routine | `habit:<key>` | routine, low, 0.7 | **Make routine** creates a daily weekday routine at the habit's time, switched off | Offered from `HabitSuggester` after 3 minutes, then every 6 hours. Not now brings it back after 21 days, Never stops it. Needs `sources.habits` and `proactive.routines` |
| Blocked routine run | `routine.blocked.<routine id>` | routine, normal, 0.8 | **Allow for this routine** saves the declined actions as grants on the routine | Only for approvals an unattended run declined that a grant could cover. Expires in 3 days. Follows `proactive.routines`. The grant chip shows on the routine row at once |
| Learned notice | `memory-learned-<hour>` | other, low, 0.95 | **Review** opens Memory. **Undo** reverts that hour's learned facts and lessons | One notice per hour, refreshed in place as more is learned. Undo also stops those facts being offered again, and refreshes Learned today. |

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
 schedule --> ScheduleService --> ReminderStore  (remind)   --+
                              --> WaitStore      (follow_up) --+--> Scheduler tick --> fire
                              --> RoutineStore   (routine)   --+
```

### Rick's reminders

A Rick-only list, kept apart from Apple Reminders (the `reminders` tool is unchanged). Table `reminders` in the main database (`rick.sqlite`), migration `v21_reminders`.

| Field | Meaning |
|---|---|
| `id` | `rm_` and 8 hex, stable |
| `title`, `why` | One line up to 200 characters; why Rick set it, up to 500 |
| `due_at`, `recurrence_json` | When; `every` or `daily` rule, none for once |
| `chat_id`, `meeting_id`, `task_id` | What it links back to |
| `status` | `open`, `done`, `snoozed`, `dismissed` |
| `notified_at`, `created_at`, `completed_at` | Surfaced, made, ended |

At most 2,000 are live and the newest 500 ended ones are kept. Indexes cover due, unfired and ended reads, so a page is O(log n + limit) and thousands cost no more than a screenful. Completing a repeating reminder moves it to its next time instead of ending it.

**Firing.** The scheduler is the only timer. Each tick calls `ReminderStore.claimDue`, which marks every live reminder whose time has come as surfaced in the same write that returns it, so no relaunch, wake or race shows one twice. Time is read fresh on every tick, so a reminder that came due while Rick was asleep or quit fires on the first tick after, soonest first, and `Reminder.grace` (10 minutes) says it was missed. `EngineHost.fireReminders` is the one swappable function; the app sets it to `ReminderFiring.fire`.

`ReminderFiring` hands each reminder to the nudge engine as `Suggestion(kind: .reminder, urgency: .urgent)`: it breaks through the daily budget and the cooldown, waits out a meeting, a fullscreen app, an open notch, typing and Focus, and expires after 6 hours (it is then sent as a notification and stays listed as Due). A timer from the `system` tool (a reminder titled `Timer: <label>`) is also spoken as "Timer done: <label>" through `SpokenAnnouncer.say` when its pill is shown and voice with the task results setting is on. Any other reminder, a meeting or a follow-up is read as its title by the same path when `ProactiveCenter.onShown` reports it (after the policy let it in); memory, side chat, routine and promise suggestions are never spoken (`SpokenProactive`). The buttons are Done (primary), Snooze 1 hour, and the card's Not now (back in 20 minutes, urgent). The id carries the due time, so a repeating or snoozed reminder is a new suggestion each time and never a duplicate. More than 3 due at once, as after a sleep, become one roll-up whose button opens Routines > One-time. The `proactive.reminders` and master switches silence only the pill: the reminder is sent as a macOS notification instead (`TaskNotifier.remind`) and stays Due in One-time. Stop Everything and the master switch keep a pending reminder.

**Routines > One-time** holds Rick’s reminders: Due, Upcoming and Done, each loaded 50 rows at a time as its last row appears, refreshed when a reminder changes and every 30 seconds while visible. A row shows the title (3 lines), the time, why (3 lines), links to the chat and the task, and Done, Snooze (15 minutes, 1 hour, tomorrow 9:00) and Delete.

### The `schedule` tool

One tool, `action` of `remind`, `follow_up`, `routine`, `list` or `cancel`; `title`, `when`, `repeats`, `note`, `id` and `allow` are the rest. `when` takes words or ISO 8601; a bare day fires at 9:00; a past time or more than a year ahead is refused. `repeats` takes `daily`, `weekdays`, `weekends`, `weekly`, day names such as `mon,wed,fri` or `every 2h`.

| Action | Stores | Asks |
|---|---|---|
| `remind` | a reminder, linked to this chat and task | A card, skipped when the person's last message asked for a reminder; undoable |
| `follow_up` | a wait of kind `time` on this chat or task | The same. At the time the chat or task resumes with the note, no model runs before |
| `routine` | a routine, the same store and rules as `rick routines add`, plus its `allow` names (up to five `tool.action`, such as `files.write`) saved on that routine as grants for this routine | Always, with the whole prompt and the allowed names, as the CLI does; unattended runs deny anything needing an approval that no grant covers |
| `list` | nothing | Never; reminders, pending follow-ups and routines, soonest first, 20 rows |
| `cancel` | ends one by id | A routine asks every time; a reminder or follow-up is reversible and follows the usual approval mode |

Every card and the answer show the next three fire times and the rule, for example `Next: Fri 2026-11-06 09:00, Sat 2026-11-07 09:00, Sun 2026-11-08 09:00 (every day at 9:00 AM)`. Writes go through `ToolGate`, so a read-only turn changes nothing and an undo cancels what was added. `schedule` is not published by `rick mcp serve`: it needs a chat or task. It is pinned once a message is about later (`TurnIntent.mentionsScheduling`).

**For wave 2.**

```swift
// ReminderStore (RStore), an actor
let r = try await core.reminderStore.add(ReminderDraft(title: "Reply to Alex", dueAt: friday, why: "You said you would send the deck", chatID: chat, meetingID: meeting))
try await core.reminderStore.complete(r.id)            // or snooze(_:until:), dismiss(_:), remove(_:)
let page = try await core.reminderStore.page(.due, limit: 50, offset: 0)   // .upcoming, .finished
// the model's tool and the engine share ScheduleService
let service = ScheduleService(reminders: core.reminderStore, waits: core.waitStore, routines: core.routineStore, tasks: core.taskStore, taskID: chatTask)
let entry = try await service.add(ScheduleRequest(kind: .followUp, note: "Ask Alex about the deck", when: tomorrow9))
```

`ScheduleRequest.kind` is `.remind`, `.followUp` or `.routine`; `plan(_:)` checks a request and returns the fire times without storing it. A morning or evening digest on a timer should be a routine that calls the `brief` tool, not a second timer.

## Promises and follow-ups

Rick offers a reminder for what you committed to, and checks back on what you are waiting for. Nothing is ever sent for you: Rick drafts, you send. Reminders go into Rick's own list (`ReminderStore`), not Apple Reminders. The code is `PromiseWatcher.swift` and `FollowUps.swift` (`App/Core`), `PromiseSpotter.swift` (`App/Chat`), and the pure parts in `RHome` (`PromiseTime.swift`, `Promises.swift`, `FollowUps.swift`).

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
                   |        +--> makes it, opens Routines > One-time (no editor exists; snooze moves it)
                   +--> ReminderStore.add(why = quote, chat / meeting links)
```

### Where it comes from

| Source | What counts | Grounding |
|---|---|---|
| Chat | After a turn, only the person's own words, and only when they say they will do something at a time. Apple's model on this Mac, or patterns when it cannot answer. Skipped when the turn already used `schedule` | The model's quote must be in the words, its task 60% grounded in them, and nothing may look like a secret |
| Meeting | When a write-up is done: action items owned by Me that are still open and have a due day or a time in their words | The action item's own text |

Chat words go to Apple's on-device model, whatever the chat's own route is, and the cloud is never involved.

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
 "check if Sam replied tomorrow 9am"  -> schedule tool, follow_up       
        |  WaitSpec(.time) on the chat or task, summary "your follow-up: ..."
        v  9:00: Scheduler.settle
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

Only a follow-up's own wait is told to the app (a `wait_until` time wait is not), and only a completed turn with a `Draft:` line produces an offer; "Sam replied" produces nothing. The resumed task runs under the same rules as before: a chat follow-up is attended, so approvals ask the person, and `mail` and `messages` send always asks. A follow-up Rick parks itself runs as a background task, so the background Sentinel mode applies to it. `proactive.follow_ups` silences the offer; the resumed work still shows in the chat or Tasks.

### Pill follows the reminder

`ReminderPills` remembers the reminder and due time behind each reminder pill (at most 50) and, on every `rickRemindersChanged`, withdraws the pill of any that is no longer live or whose due time moved: done, dismissed, deleted or snoozed in One-time, whether the pill is showing, queued or waiting out a meeting. O(tracked) reads per change. The pill's own Done and Snooze end the suggestion first, so this changes nothing for them.

### Cost

The time reader is a handful of regex passes. The chat pass costs nothing unless the words have a first person commitment and a time, and then one short on-device call. The offer step is O(found * (offered + live reminders)) with both capped (200 offered, 500 reminders read). Nothing is stored beyond the engine's own ledger.
