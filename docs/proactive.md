## Screen digest

Rick reads each closed hour of what was on your screen with Apple's on-device model, keeps a short summary and the things worth acting on, and watches live frames for the same error coming back. It lives in `RTimeline` (`Digest*.swift`, `StuckDetector.swift`). Nothing here reads the screen with a cloud model, whatever the route is, and nothing goes into Memory without a person approving it (wave 2).

```
 capture (redacted text, per frame)
      |                         \
      | closed segments          \  every frame, no model
      v                           v
 DigestService.runPass      StuckDetector.observe
  hour by hour from cursor   same error N times in M min, same app
      |                           |
      v                           |
 chunk to the 8K window           |
 -> model.read (@Generable)       |
 -> ground quotes in the text     |
      |                           |
      v                           v
 digests + digest_items   -----> newItems() stream  ----> nudge engine
 (timeline.sqlite)               items(since:), digests(in:)
```

### When it runs

A pass runs only when all of these hold, checked before every model call:

- `timeline_enabled` and `timeline_digest` are on (the digest follows Time Travel; `timeline_digest` defaults to true).
- Apple's model is available (`AppleSystemModel.status`). If it is not, the pass stores nothing and the cursor does not move.
- No chat turn is running and the system is not short of memory (`FoundationChatModel.isRunning`, `isUnderMemoryPressure`). A turn that starts mid-pass stops the pass at the next chunk, and the hour is read again next time.
- The resolved power profile is not `saver` (Low Power Mode, a nearly empty battery or a hot Mac all resolve to it) and the thermal state is below serious.

Work is capped per pass: 2 hours, 6 model calls, at most 3 chunks per hour (the longest segments are read first, so a busy hour is sampled, never skipped). A pass runs 60 s after start, then every 10 minutes. Stopping the service cancels it with the rest of maintenance, inside the bounded stop.

### What it reads

- Hours are fixed epoch hours. An hour is read once it ended 5 minutes ago and no segment that started in it can still be open.
- A cursor (`digest_cursor`) moves only when an hour is finished, in the same transaction as its digest, so a stopped or failed pass resumes where it was. `digests.start_ts` is unique, so reading an hour twice stores nothing twice. An hour that fails 3 passes is skipped. A first pass reaches back 24 hours at most.
- Only text the capture already redacted is read (`frames.text`). The pass checks again: gap segments have no text, and a segment of an excluded or sensitive app, Rick itself or a private window is skipped even if capture stored it.
- Segment text is distinct lines, cut to 6000 characters per segment, chunked on line boundaries to half the model's context (three characters a token).

### Items

Each item has a kind (`person`, `project`, `deadline`, `promise`, `openLoop`, `error`, `other`), a sentence, the supporting quote, a confidence from 0 to 1, an optional due date, the source segment, a representative frame, the app and the time the quote was on screen.

A model item is kept only when its quote is really in the text of one of the chunk's segments (case, accents and spacing aside; the stored quote is the screen's own wording), the item's words mostly appear in that segment, nothing in it looks like a secret (`SecretGuard`), and its confidence is at least 0.3. The frame is the first one that held the quote. At most 20 per hour. The id is a hash of the hour, kind and words, so it is stable for dedupe.

### Stuck signal

`StuckDetector` needs no model. For each frame it finds error-like lines (fixed phrases such as `error:`, `build failed`, `permission denied`, `command not found`; a nonzero exit code; HTTP 4xx or 5xx), skips "0 errors" style lines, and normalizes digits away so a changed line number is the same error. The same error in the same app seen 3 times, at least 30 s apart, inside 10 minutes, emits one `error` item with `count`, then stays quiet for 15 minutes. It is not stored. State is at most 64 tracked errors with 6 times each.

### API

```swift
// TimelineService.digest : DigestService
func digests(in: DateInterval) async throws -> [ScreenDigest]
func items(since: Date, kinds: Set<DigestItem.Kind> = [], minConfidence: Double = 0, limit: Int = 100) async throws -> [DigestItem]
func newItems() -> AsyncStream<[DigestItem]>   // digest items and stuck errors, one stream per call
```

`items(since:)` filters on when the quote was on screen. `newItems()` delivers only what is found after the call.

### Storage and cost

Migration `v4_digests` adds `digests` (unique `start_ts`), `digest_items` (indexes on `ts, kind`, `digest_id`, `segment_id`, and `frame_id`), `digests_fts` (FTS5 over summary, topics and item text, kept by triggers) and `digest_cursor`. Item rows cascade from their digest and their segment, and a deleted frame leaves the item with no frame.

- Reading a window is O(log S + segments in the hour + characters read) through `segments_time` and `frames_segment`. A pass is O(chunks * model) with the caps above. `digests(in:)` is O(log D + k) and `items(since:)` O(log I + k).
- Search: `timeline` search fuses a third ranking, the segments of the hours whose digest matches (`digests_fts`, up to 5 hours and 3 segments each), with the keyword and meaning orders. O(5 * (log S + segments in the hour)) extra.
- Deletion: range delete, segment delete and retention remove the digests of every hour they touch, with their items and search rows. A digest summarizes a whole hour, so deleting inside it removes the hour. Retention drops digests whose hour ended before the cutoff and items older than it. Deleting all data removes `timeline.sqlite` with them.

## Nudge engine

One owner decides every unprompted thing Rick says: `ProactiveCenter` (`Packages/RickKit/Sources/RHome/ProactiveCenter.swift`), judged by the pure `ProactivePolicy` (`ProactivePolicy.swift`). Producers submit a `Suggestion` and never show anything themselves. The notch and the notification fallback only draw what the center holds. `RickCore.proactive` is the one instance.

```
 producer (reminder, promise, follow-up, stuck, memory, brief, meeting)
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
              (wave 2 brief)        |   Yes / row action -> producer's handler
                                    |   Not now  -> snooze 4 h (20 min if urgent)
                                    |   Never    -> blocks id and pattern, saved
                                    v
                     tick() every 15 s and on every notch change:
                     expired -> dropped, unanswered pill -> brief after 10 min,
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
| 10 | Brief kind | deferred through a suppression, the boot hold or quiet hours, else pill. Exempt from score, budget and cooldown |
| 11 | Score under 0.4 (confidence, less 0.15 for low urgency) | silent (lowConfidence) |
| 12 | fyi | briefOnly |
| 13 | Volume off | briefOnly |
| 14 | Score under the volume's threshold plus the budget ramp | briefOnly (lowConfidence) |
| 15 | First 2 minutes after launch | briefOnly (boot) |
| 16 | Quiet hours | briefOnly (quiet) |
| 17 | Meeting, fullscreen, Focus, notch open, or dictation or a reply running | briefOnly (the suppression) |
| 18 | Less than 5 min (scaled by volume) since any pill, or inside the kind's cooldown | briefOnly (cooldown) |
| 19 | Today's budget used up | briefOnly (budget) |
| 20 | Otherwise | pill, or pill and notification when no notch can show a pill |

Volume sets the numbers. Nothing is hardcoded in the UI.

| Volume | Daily budget | Confidence needed | Spacing |
|---|---|---|---|
| Off | 0 (urgent only) | brief only | x2 |
| Low | 2 | 0.85 | x2 |
| Normal | 5 | 0.70 | x1 |
| High | 10 | 0.55 | x0.5 |

The threshold climbs by up to 0.15 as the day's budget fills, so the last nudge of a day must be a better one. The budget is per calendar day. Base cooldowns: reminder 10 min, promise, follow-up and other 30 min, memory 45 min, stuck 60 min, meeting and brief none. After 2 dismissals in a row of a kind, each further dismissal doubles that kind's cooldown, up to a day; an accepted suggestion ends the streak, and a streak older than 3 days is forgotten. Quiet days produce nothing: nothing submitted, or nothing above the threshold, shows no pill, no badge and no notification.

**Suppressions** (`ProactiveSuppression`): a meeting recording or being offered (`MeetingController`), a fullscreen app (`NSApp.currentSystemPresentationOptions`), a notch panel open, talking to Rick (dictation, or a reply running; typing in the composer needs the notch open, so it is covered by the open panel), and a macOS Focus (`INFocusStatusCenter`, read only after the person allowed it; it is asked for when "Stay quiet during a Focus" is turned on, never unprompted, and macOS reports nothing otherwise, so Focus then counts as off). Non-urgent items blocked by one go to the brief queue, because by the next calm moment they are no longer timely. Urgent items are queued, not dropped: they wait at the front and show at the first allowed moment (checked every 15 seconds and whenever the notch opens or closes), unless they expire first, so a producer should give an urgent item an expiry. A pill already up when a meeting, fullscreen app or Focus begins is parked and returns when it ends. An open notch or typing does not take back a pill the person is already looking at. Quiet hours are softer than these: urgent items pass them.

**Surfaces.** A closed notch floats the compact pill (the kind's icon, the title, "+N" for the queue, and a cross that means Not now). Tapping it opens the panel on Chat with the card in the pill's slot: title, detail or sections of rows, the producer's buttons, then Hide, Not now and Never for this, and "N more waiting". The card scrolls inside the room the canvas leaves, so the buttons stay on screen. A hover-opened panel does not expand a waiting suggestion; the pill returns when it closes. Where no pill can float (a compact fullscreen handle, or dictation holding the pill) the notch pulses with a sparkle badge, like a waiting meeting offer, and the badge or handle opens the card. When the decision says notify and macOS notifications are already allowed (the engine never asks for permission), the `suggestion` category posts a banner with Yes (the primary action) and Not now; a tap opens the card. A card is generic: `Suggestion.card` is `SuggestionCard(sections:)`, each section holding rows with their own actions, so the briefs reuse it.

**Settings.** Settings, General, Proactive. Everything is one `proactive` object in `~/.rick/settings.json`:

| Key | Default |
|---|---|
| `proactive.enabled` | true. The master switch: off clears what waits, cancels banners and silences all of it |
| `proactive.volume` | `normal` (`off`, `low`, `normal`, `high`) |
| `proactive.reminders`, `promises`, `follow_ups`, `stuck_helper`, `screen_memory`, `brief` | true |
| `proactive.morning_brief`, `evening_brief` | true |
| `proactive.morning_brief_minute`, `evening_brief_minute` | 360 (6:00), 1080 (18:00); minutes after midnight, the first unlock after |
| `proactive.quiet_hours`, `quiet_start_minute`, `quiet_end_minute` | false, 1320, 480 |
| `proactive.respect_focus` | true |

Stop Everything calls `clearPending()`: pills, parked and waiting items and their banners go, the brief queue stays, and nothing is blocked or counted as a dismissal. The master switch also clears the brief queue. It governs the nudge engine; meeting offers, task notifications and memory suggestions keep their own switches.

**State** is under `~/.rick/proactive`, so Delete All Data removes it: `state.json` holds the declined set (Never entries, snoozes), the delivered ledger (7 days), dismissal streaks, last shown times and today's count; `history.jsonl` is the tuning log, capped at 500 lines. Each line is a decision (`silent`, `briefOnly`, `deferred`, `pill`, `pillAndNotification`, with its reason) or an answer (`accepted:<action>`, `chosen:<action>`, `dismissed:<action>`, `notNow`, `never`, `ignored`, `expired`, `withdrawn`, `cleared`), with the kind, urgency, confidence and the title cut to 80 characters, and never the detail. A promise title carries the on-device model's one-sentence reading of what was on screen, so those lines are the one place screen-derived words reach this file; Delete All Data removes it, a Time Travel deletion does not. Settings shows the last dozen under Recent activity, a reset for Never entries, and a test suggestion.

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
let held = center.takeBriefQueue()                // the brief's content, best first
```

Use a stable id (the same thing gives the same id), give urgent items an expiry, and put what "Never for this" should also block in `pattern`. Check `center.isEnabled` before doing work only a nudge would use. Resubmitting a waiting id refreshes it, so a watcher may submit freely. A test or a producer's tests pass `ProactiveEnvironment` (clock, calendar and each suppression as closures) and `home: nil` for an in-memory center.

## Screen memory

Rick suggests durable facts it noticed on your screen, such as a person and their role, a project or a preference. Each one waits in a review list and is saved to Memory only when you say so. Screen text never leaves this Mac: the facts come from digest items that Apple's on-device model wrote, and the only model this feature may wake is Apple's, to shorten a long item. The code is `RTimeline/ScreenMemory.swift`.

```
 digest item (newItems() stream, plus the last 24 h at launch)
      |
      v
 ScreenMemoryProducer.consider        off when proactive.enabled or proactive.screen_memory is off
  kind person, project, other         (deadline, promise, openLoop, error belong to other features)
  confidence >= 0.6
  already suggested, saved or dismissed? -> skip
  text over 160 chars -> on-device one-line rewrite, kept only when 60% of its words are in the text
  60% of the fact's words are in the screen quote
  MemoryStore.checked (secret, 300 chars, source)
  MemoryStore.search -> 75% of its words already in a saved memory? -> skip
      |
      v
 ScreenMemoryInbox (screen-memory.json)  -----> Memory > Suggestions (Time Travel tab)
      |                                          [Show me] [Edit] [Dismiss] [Save]
      | new ones added                              |            |          |
      v                                             |            |          v
 ProactiveCenter.submit(kind .memory, fyi, low)     |            |   MemoryStore.remember(text, source: quote)
  "Rick noticed 3 things worth remembering"         v            v
  -> brief queue, never a pill                  frame in      closed for good
  action Review opens Memory > Suggestions      Timeline      (id and wording)
```

**Gate.** `proactive.screen_memory` (Settings, Proactive) with the master switch. Off, the producer reads nothing and submits nothing, and the engine would silence a `.memory` suggestion anyway (check 6). The list stays: suggestions already found remain until you answer them. Time Travel and the digest must be on for any item to exist.

**Not spammy.** One suggestion with a fixed id (`screen-memory`) covers every batch: a later batch refreshes the waiting one in place with the new total, and answering the last pending item withdraws it. It is `fyi` and low urgency, so the engine sends it to the brief, never to a pill or a notification.

**Review list.** Newest first, a lazy list, each row with the source app icon, the fact (editable before saving, up to 6 lines), the quote it rests on, the app and the time seen, Show me (opens the Timeline on the frame; absent when retention removed it), Dismiss and Save. Zero items shows a short note, or says the switch is off. Save runs the same checks as `memory` save, so an edit that looks like a secret or runs past 300 characters is refused with the reason and stays in the list. The source stored with the memory is the screen's quote.

**Store.** `~/.rick/proactive/screen-memory.json`, owner-only, removed by Delete All Data with the rest of that folder:

```json
{ "pending": [ { "id": "<digest item id>", "text": "...", "quote": "...", "bundleID": "...", "appName": "...", "time": "ISO-8601", "frameID": 12 } ],
  "closed": [ "i:<16 hex>", "t:<16 hex>" ] }
```

`pending` holds at most 100 (the oldest drops first). `closed` is the answered set: a short SHA-256 of the item id (`i:`) and of the lowercased letters and digits of the wording (`t:`) for everything saved or dismissed, at most 2,000 (the oldest is forgotten first). So an answered suggestion never returns for the same item or the same words, and its text is not kept. The `until` expiry idea is not used: `MemoryStore` has no expiry, and its format is unchanged.

**Chat chips.** The declined set of the chat memory chips (`MemorySuggester`) is now kept in `~/.rick/proactive/declined-facts.json` too, so a decline survives a relaunch. It is still capped at 100 and cleared when full.

## Stuck helper

Rick offers help when the same error keeps coming back, and looks at the screen only after you ask. Detecting is `StuckDetector` (no model, on this Mac); the producer is `StuckHelper` (`App/Core/StuckHelper.swift`).

```
 StuckDetector (3 sightings in 10 min)
        | newItems(): DigestItem .error, id "stuck-..."
        v
 StuckHelper.offer -> Suggestion(.stuck) -> ProactiveCenter
        |                                    pill: "Stuck on this Terminal error?"  [Help] [x]
        |                                    Not now, Never for this: the engine's own
        v  Help
 chat opens on a fresh conversation:
   [frame chip] "About this screen (...): I keep hitting this error in Terminal: <line>. Help me fix it."
        |
        +-- route is Local ------> sent at once
        +-- Auto, Private Cloud, cloud -> waits in the composer; Send meets the cloud gate
```

### What it offers

- Only live stuck signals: kind `error` with an id starting `stuck-`. An error the hourly digest found is not "stuck right now" and is ignored, as is every other kind.
- The id is the item's id, so the same sighting never doubles. `pattern` is `stuck:<bundle id>:<hash>` of the error line with digits removed, so "Never for this" blocks that error in that app whatever its line number, and the saved list holds no screen text.
- Confidence is 0.7 at 3 sightings and 0.05 more for each further one, up to 0.9, so at Low volume (0.85) it takes 6 sightings. Urgency is normal, the audience is `needsYou`, and the suggestion expires after 20 minutes.
- Title "Stuck on this <app> error?", detail the error line on one line cut to 120 characters (it is already redacted by the capture). The only button of its own is Help; Not now and Never come from the engine. The engine's own cooldown (stuck, 60 minutes), budget, quiet hours and suppressions decide when it shows. The `proactive.stuck_helper` switch is checked by the engine (decision order 6), not repeated here.

### Help

Help opens the chat and starts a new conversation (a reply in progress is never replaced: the question joins the draft instead). The frame goes in through the same path as "Ask Rick about this" (`ChatStore.ask(about:)`, `FrameAttachment.plan`), so the privacy rules apply as they do there: a hidden screen is not attached, a frame past retention falls back to the question alone, and a chat that could never send the picture keeps it out. Nothing about the gate is bypassed or duplicated.

Auto-send decision: the question is sent at once only when the chat's route is Local, because then nothing can leave the Mac. Every route that can leave it (Auto, Private Cloud, a cloud provider) leaves the picture and question in the composer for one tap on Send. Auto is treated as able to leave because the router picks the model only when a message is sent. The send is then the ordinary turn: `TurnKit` withholds the screenshot when `timeline_cloud_access` is off, and asks "Send Time Travel frame N to ...?" every time when it is on.

### Lifecycle

The subscription (`StuckHelper.apply(enabled:)`) follows Time Travel: it runs while capture is on and not paused, and `stop()` ends the stream and withdraws what it offered. It stops on:

- Time Travel turned off or paused (`onTimelineChange`).
- Quit, and Delete All Data (the quiesce step).

Stop Everything does not stop it: capture stays as set, so the helper keeps listening with it. Stop Everything still clears the pills that are waiting or showing (`ProactiveCenter.clearPending`), and a later stuck error is offered as usual.

Starting is a no-op while it runs, so settings changes do not stack subscriptions. Cost is O(items) per batch and one stored task and id set; nothing is stored or logged, and the proactive history keeps only the title.

## Daily brief

Rick gives one short card at the start and the end of the day, built in code with no model. The builder is `BriefBuilder` (`Packages/RickKit/Sources/RHome/DailyBrief.swift`), the clock is `BriefScheduler` (`BriefScheduler.swift`), and the app side that reads the real stores and listens for unlocks is `App/Core/BriefLive.swift`. A brief is a `Suggestion(kind: .brief)`, so the nudge engine still decides when it shows, and the card is the generic `SuggestionCard`.

```
 unlock / wake / clock or zone change / launch / 60 s tick
        |  BriefScheduler.evaluate
        v
 due?  switches on, time passed, not yet today, not within 12 h of the last one
        |  yes
        v
 BriefBuilder.gather   (the only async part, each source answers [] on failure)
  calendar, reminders, screen digest, meetings, tasks, follow-ups, screen time
        |
        v
 BriefBuilder.build(gathered, queued: center.briefQueue)     pure
        |
   no rows? ---> silent, read again in 30 min (nothing is marked)
        | rows
        v
 takeBriefQueue, mark the day done (briefs.json), submit "brief.<kind>.<yyyy-MM-dd>"
        v
 pill "( Good morning: 3 things > )"  ->  tap opens the card, never takes focus
```

### What is in each brief

| Brief | Section | From |
|---|---|---|
| Morning | Today | Today's calendar events (only after Calendar access was allowed; never prompts), with the summary of the last related meeting as a hint |
| | Due today | Rick's reminders due today and overdue ones, overdue first |
| | Loose ends from yesterday | Promises and open loops from the screen digest since yesterday (confidence 0.5 or more), tasks that need you, and your open meeting action items |
| | Follow-ups today | Pending time follow-ups that come due today |
| | Rick noticed | Whatever the engine held for the brief, such as "Rick noticed 3 things worth remembering" |
| | Yesterday | One line of screen time per app (3 apps of at least 5 minutes, and meetings held) with the top topics under it. Shown only when the brief has something else to say |
| End of day | Today | The same line for today so far; the day's summary alone is enough to post when there is at least 15 minutes of screen time or a meeting |
| | Left | Open promises and loose ends from today, tasks that need you, open meeting action items, and reminders due tomorrow |
| | Rick noticed | The held queue |

A held suggestion is shown with its own words. Its buttons do not survive `takeBriefQueue` (the engine drops the handlers), so its row opens where its links lead: Review for memory, otherwise the reminders list, the frame, the task or the chat. A held `.brief` is never nested in a brief.

Rows per section are capped at 5. Past that the section ends with "+N more", which opens the reminders list or Time Travel. The title counts every thing, hidden ones included: "Good morning: 3 things" (before noon), "Good afternoon: ..." (later), "Your day: 4 things". Empty sections are hidden, text is cut to 140 characters, and the same wording from two sources shows once.

### Row buttons

| Button | Does |
|---|---|
| Done (reminder rows) | Completes the reminder and takes the row off the open card; the brief goes when nothing is left |
| Open | Reminders list, the frame on the Timeline, the task, or the chat, through the same routes as `rick://` links |
| Review | Opens Memory > Suggestions |
| Remind me tomorrow (card button) | One reminder at 9:00 tomorrow in your time zone for each loose end or left item, keeping its frame, task, chat or meeting link. Reminders that already exist are not copied. Shown only when there are such items |

### When it comes

| Rule | Detail |
|---|---|
| Switches | `proactive.enabled`, `proactive.brief`, and `morning_brief` or `evening_brief`, read at every check. Off reads nothing |
| Morning | At the first check after `morning_brief_minute` (6:00) on a day with no morning brief yet, and before the evening time, so there is no "Good morning" at night |
| Evening | At the first check after `evening_brief_minute` (18:00) on a day with no evening brief yet, until midnight |
| First unlock | The `com.apple.screenIsUnlocked` notice checks at once. Wake, screen wake, session active and a clock or zone change check too, but wait until the Mac is in use (`SystemPresence`: not asleep, not locked). A 60 s tick covers a Mac with no lock screen and an app launched late |
| Once a day per kind | The record is `~/.rick/proactive/briefs.json` (day and time of each kind), so a relaunch the same morning does not repeat it. Delete All Data removes it with that folder |
| Asleep through the time | The first check after it posts, within the window above. A brief for a day that passed is never made up |
| Late launch | Same as asleep: launching at 19:30 gives the evening brief and no morning one |
| Zone change | The day is read in the current zone, but a brief of one kind is never repeated within 12 hours, so flying east does not give two |
| Zero content | Nothing is posted and the day is not marked. It is read again no sooner than 30 minutes later, in memory only, so something that turns up later still gets its brief. On a quiet day nothing shows at all |
| Engine decisions | Submitted with id `brief.<kind>.<yyyy-MM-dd>`, pattern `brief:<kind>`, expiry at the end of the day, urgency normal. The engine defers it through a meeting, fullscreen, Focus, an open notch, the 2-minute boot hold and quiet hours, and Never for this on it blocks that kind from then on. Posting marks the day whatever the engine does with it |

The held queue is taken only when a brief is posted, so a day with nothing to say leaves it for later. An unanswered brief pill returns to the queue after 10 minutes like any pill and lapses at midnight.

Privacy: the digest's sentences are shown only in the card on this Mac. The notification fallback carries only the title ("Good morning: 3 things"), the proactive history keeps only the title, and no model reads any of it.

Not built: a one-line model summary of yesterday. The line is made from activity totals and digest topics in code.

## Tools and scheduling

Rick reads Time Travel and sets things for later with these model tools. All of them live in `RTools` and are covered by `RToolsTests`, `RStoreTests` and `REngineTests`.

```
 timeline search ----+
 timeline activity --+--> TimelineSearching --> TimelineStore (no model, indexed ranges)
 timeline around ----+
 timeline frame  -----> + FrameAttachPolicy (text and picture withheld for hidden frames)

 schedule --> ScheduleService --> ReminderStore  (remind)   --+
                              --> WaitStore      (follow_up) --+--> Scheduler tick --> fire
                              --> RoutineStore   (routine)   --+
```

### Screen tool

One tool, `timeline`, with an `action`:

| Action | Arguments | Gives |
|---|---|---|
| `search` | `query`, `from`, `to`, `app`, `limit` (default 8, at most 20), `offset` | Ranked segments with a frame id each. A full page ends with the offset to call next |
| `activity` | `from`, `to`, `app` | Time per app over the range, the top 3 windows and 3 sites of each, at most 10 apps |
| `around` | `from` (the moment), `minutes` (default 5, 1 to 60) | The 10 segments nearest the moment, oldest first, each with a frame id to open |
| `frame` | `id` | App, window, URL, text and, for a model that reads images, the picture |

`activity` is one range read of the segments that overlap the range plus a sort, O(log S + k log k) for k segments, with no model and no frame read. `around` is O(log S + k + 10 log F). A bare day such as `yesterday` covers that whole day; a moment without a time is the middle of its day.

`frame` applies `FrameAttachPolicy`, the same rule as "Ask Rick about this": the capture's own rules as they stand now. A frame of an app excluded after it was kept, of a private window, or whose text had something masked answers with one line and returns no text and no picture. `ToolSystem.frameAllowed` supplies the rule and is closed until the app sets it.

Cloud gating is unchanged and covers every screen tool: a turn that can reach a cloud model gets none of them unless `timeline_cloud_access` is on, and then each call asks first, naming the destination. A call from `rick mcp serve` or `rick tools` always asks.

**Use on demand.** With Time Travel on, the system prompt carries one line, "Past screens and time spent per app are in Time Travel: use the timeline tool, never guess." Once a message in the conversation is about the past (`TurnIntent.mentionsScreenHistory`, for example "what did I do", "screen time", "timeline"), the `timeline` tool is pinned direct for the rest of the conversation and the line is dropped. Pinned tools count against the tool budget, window / 8 (`TurnKit`); it is never added past it, so on a small window the rest of the tools move behind `find_tools`.

### Rick's reminders

A Rick-only list, kept apart from Apple Reminders (the `reminders` tool is unchanged). Table `reminders` in the main database (`rick.sqlite`), migration `v21_reminders`.

| Field | Meaning |
|---|---|
| `id` | `rm_` and 8 hex, stable |
| `title`, `why` | One line up to 200 characters; why Rick set it, up to 500 |
| `due_at`, `recurrence_json` | When; `every` or `daily` rule, none for once |
| `frame_id`, `chat_id`, `meeting_id`, `task_id` | What it links back to |
| `status` | `open`, `done`, `snoozed`, `dismissed` |
| `notified_at`, `created_at`, `completed_at` | Surfaced, made, ended |

At most 2,000 are live and the newest 500 ended ones are kept. Indexes cover due, unfired and ended reads, so a page is O(log n + limit) and thousands cost no more than a screenful. Completing a repeating reminder moves it to its next time instead of ending it.

**Firing.** The scheduler is the only timer. Each tick calls `ReminderStore.claimDue`, which marks every live reminder whose time has come as surfaced in the same write that returns it, so no relaunch, wake or race shows one twice. Time is read fresh on every tick, so a reminder that came due while Rick was asleep or quit fires on the first tick after, soonest first, and `Reminder.grace` (10 minutes) says it was missed. `EngineHost.fireReminders` is the one swappable function; the app sets it to `ReminderFiring.fire`.

`ReminderFiring` hands each reminder to the nudge engine as `Suggestion(kind: .reminder, urgency: .urgent)`: it breaks through the daily budget and the cooldown, waits out a meeting, a fullscreen app, an open notch, typing and Focus, and expires after 6 hours (it then stays listed as Due). The buttons are Done (primary), Snooze 1 hour, and the card's Not now (back in 20 minutes, urgent). The id carries the due time, so a repeating or snoozed reminder is a new suggestion each time and never a duplicate. More than 3 due at once, as after a sleep, become one roll-up whose button opens History > Reminders. The `proactive.reminders` and master switches silence the pill; the reminder stays Due in History.

**History > Reminders** sits beside Chats and Tasks: Due, Upcoming and Done, each loaded 50 rows at a time as its last row appears, refreshed when a reminder changes and every 30 seconds while visible. A row shows the title (3 lines), the time, why (3 lines), links to the chat, the screen (the frame in Time Travel, the same target as a `rick://` frame link) and the task, and Done, Snooze (15 minutes, 1 hour, tomorrow 9:00) and Delete.

### The `schedule` tool

One tool, `action` of `remind`, `follow_up`, `routine`, `list` or `cancel`; `title`, `when`, `repeats`, `note` and `id` are the rest. `when` takes words or ISO 8601; a bare day fires at 9:00; a past time or more than a year ahead is refused. `repeats` takes `daily`, `weekdays`, `weekends`, `weekly`, day names such as `mon,wed,fri` or `every 2h`.

| Action | Stores | Asks |
|---|---|---|
| `remind` | a reminder, linked to this chat, task and an attached screen | A card, skipped when the person's last message asked for a reminder; undoable |
| `follow_up` | a wait of kind `time` on this chat or task | The same. At the time the chat or task resumes with the note, no model runs before |
| `routine` | a routine, the same store and rules as `rick routines add` | Always, with the whole prompt, as the CLI does; unattended runs deny anything needing an approval |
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

`ScheduleRequest.kind` is `.remind`, `.followUp` or `.routine`; `plan(_:)` checks a request and returns the fire times without storing it. A morning or evening brief should be a routine or a `Suggestion(kind: .brief)` from `ProactiveCenter`, not a second timer.

## Promises and follow-ups

Rick offers a reminder for what you committed to, and checks back on what you are waiting for. Nothing is ever sent for you: Rick drafts, you send. Reminders go into Rick's own list (`ReminderStore`), not Apple Reminders. The code is `PromiseWatcher.swift` and `FollowUps.swift` (`App/Core`), `PromiseSpotter.swift` (`App/Chat`), and the pure parts in `RHome` (`PromiseTime.swift`, `Promises.swift`, `FollowUps.swift`).

```
 screen digest (.promise, .deadline)   chat turn (your own words)   meeting write-up (items for "Me")
        |  on-device                      |  Apple model or patterns        |
        v                                 v                                 v
        +----------------> PromiseCandidate (what, quote, due, links) <-----+
                                   |  needs a quote and a future time, confidence >= 0.6
                                   |  same text + same day as one already seen or in Rick's list? -> dropped
                                   v
              Suggestion(.promise)  "Remind you Fri 10:00 AM: Send the deck to Sam?"
              detail "Seen in Slack: "I'll send the deck to Sam by Friday""
                 [Yes]  [Change time]  (Not now, Never come from the engine)
                   |        |
                   |        +--> makes it, opens History > Reminders (no editor exists; snooze moves it)
                   +--> ReminderStore.add(why = quote, frame / chat / meeting links)
```

### Where it comes from

| Source | What counts | Grounding |
|---|---|---|
| Screen | Digest items of kind `promise` or `deadline`, confidence 0.6 or more, with a due day or a time in the words (read from when it was on screen). The last 24 hours at launch, then the live stream | The item's quote |
| Chat | After a turn, only the person's own words, and only when they say they will do something at a time. Apple's model on this Mac, or patterns when it cannot answer. Skipped when the turn already used `schedule` | The model's quote must be in the words, its task 60% grounded in them, and nothing may look like a secret |
| Meeting | When a write-up is done: action items owned by Me that are still open and have a due day or a time in their words | The action item's own text |

Screen text is read only on this Mac, because digest items are on-device. Chat words go to Apple's on-device model, whatever the chat's own route is, and the cloud is never involved.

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
- Urgency is normal, and urgent only when due within 2 hours. It expires before the due time (5 minutes early, never past half the wait, never later than 24 hours). Confidence is the source's own: the digest's, 0.75 from the model in a chat, 0.7 from patterns, 0.8 from a meeting, so Low volume sends the weaker ones to the brief.
- `proactive.promises` and the master switch silence it in the engine (check 6); the watcher also reads them before doing any work.

### Meetings

Meeting detail has "Remind me (Rick)" beside "Add to Reminders" on each action item and as a bulk button. It adds to Rick's list with no approval (it is Rick's own and reversible), due on the item's day, or tomorrow 9:00 when it has none, linked to the meeting. The Apple Reminders button is unchanged. The item then shows "In Rick's reminders".

### Follow-ups

```
 "check if Sam replied tomorrow 9am"  -> schedule tool, follow_up       (or the digest offer below)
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

**From the screen.** A digest `openLoop` that reads as waiting on someone ("waiting for Sam's reply", "no response from the vendor", "hasn't replied") with confidence 0.6 or more becomes an fyi, low urgency `.followUp` suggestion: "Want me to check on this tomorrow?", detail the app and the item. fyi goes to the brief unless the engine decides otherwise. Yes calls `FollowUps.park`: a background task in the `waiting` state plus `ScheduleService.add(.followUp)` for tomorrow 9:00, so the scheduler is still the only timer. If the follow-up cannot be set, the task is cancelled rather than left waiting.

### Pill follows the reminder

`ReminderPills` remembers the reminder and due time behind each reminder pill (at most 50) and, on every `rickRemindersChanged`, withdraws the pill of any that is no longer live or whose due time moved: done, dismissed, deleted or snoozed in History, whether the pill is showing, queued or waiting out a meeting. O(tracked) reads per change. The pill's own Done and Snooze end the suggestion first, so this changes nothing for them.

### Cost

A digest batch is O(items * length of their words); the time reader is a handful of regex passes. The chat pass costs nothing unless the words have a first person commitment and a time, and then one short on-device call. The offer step is O(found * (offered + live reminders)) with both capped (200 offered, 500 reminders read). Nothing is stored beyond the engine's own ledger.
