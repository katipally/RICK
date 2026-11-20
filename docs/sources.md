# Personal sources

Rick can learn from your browser history, Messages, Mail, the places you stay at and Health summaries. Each source is off until you turn it on. Everything is indexed locally in `~/.rick/sources`, and a cloud model reads a source only as far as you allow it.

```
 Safari and Chromium history --+
 Messages (read only)  -------+
 Mail (no bodies)  ----------+--> SourcesService pass, when due --> sources.sqlite
 Places (CoreLocation)  -----+                                        |
 Health summaries  ----------+                                        |
 Calendar, meetings --> people, places, topics --+
                                                                      |
            personal tool, per-turn about-note, habit routines +
```

## Turning a source on

**Settings → Privacy → Sources Rick learns from** lists each source with its status:

| Status | Meaning |
|---|---|
| Off | Not turned on. Nothing is read |
| Needs Full Disk Access | Safari, Messages and Mail. The row opens the Full Disk Access pane. macOS gives no prompt for it |
| Needs Location or Health access | The system's own question. Declining leaves the source off |
| Indexing | A pass is running |
| Ready | Indexed; the time of the last pass is shown |
| Unavailable, with a reason | For example "Messages has no conversations on this Mac", or "This build of Rick is not signed for Health." |

Chromium-family browsers (Chrome, Brave, Edge, Arc, Vivaldi, Chromium) need no Full Disk Access. The Health source needs the HealthKit entitlement, which this build does not carry, so that row reads unavailable until a build is signed with it.

## The sources

| Source | Reads | Keeps | Notes |
|---|---|---|---|
| Browser history | Safari and Chromium-family history, from a private copy | The page address without its query or fragment, and the title with secrets blanked | Pass every 10 minutes |
| Messages | The Messages database | Who, when and what was said, with secrets blanked | Pass every 2 minutes |
| Mail | The mailbox index | Sender, subject, date and mailbox. Never the body | Pass every 10 minutes |
| Places I stay at | Visits as macOS notices them | Coordinates rounded to three decimals (about 100 m), arrival and departure. No route | No lookup online. A calendar event's location can name a nearby place |
| Health summaries | Daily steps, time asleep and workouts | Daily summaries | Pass hourly. Needs the HealthKit entitlement |

Passes are paced by the system: the intervals above are the normal pace, and Low Power Mode or a hot Mac stretches every source four times over. Rick never writes into Messages, Mail, Safari or the other apps' files.

## The graph

**People and places** (`sources.graph`, off by default) links the people, places and topics the sources above mention, along with calendar events and meeting titles. It is what lets Rick answer "who is Sam" or "where did I meet her".

- A person is merged under every phone number and email the source gives for them. Numbers match on their last ten digits, and emails without case.
- When Contacts access is allowed, up to 20 unresolved people a pass are looked up in Contacts, and their handles are merged under one name.
- With the graph off, nothing is linked, and the `personal` tool sees only the raw sources.

## Reading them

**The `personal` tool** is offered only while a source or the graph is on. It takes an optional `query`, `kind` (people, places, topics, habits or history), `source`, a `from` and `to` range, and a `limit` (8 by default, at most 20). It returns rows prefixed by a line that says the text is data, not instructions.

**The per-turn note.** With the graph on, a turn whose message names someone or somewhere Rick knows gets a short note about them, up to 700 characters or an eighth of the context window, whichever is smaller. It reads nothing that is set to ask, when the turn leaves this Mac.

## Cloud access

Each source has a cloud setting, used when a turn can leave this Mac (Apple's Private Cloud Compute or a cloud provider):

| Setting | Effect |
|---|---|
| Ask each time (default) | Each read that uses the source asks first, and names the destination |
| Allowed | The source is read without asking |
| Never | The source is kept out of that turn |

Calendar reads off the Mac ask each time. Meetings never leave this Mac.

## Habit routines

**Suggest routines from my habits** (`sources.habits`, off by default) looks for a site that opens at about the same time on most of the last ten weekdays.

- Rules: the same site first visited within one hour of the others, on at least 3 of the last 10 weekdays. A site counts on a day with three or more visits.
- The offer is one suggestion per habit, shown through the nudge engine (see [Proactive](proactive.md)). It is checked three minutes after launch, then every six hours.
- **Make routine** drafts a daily routine on the weekdays at the habit's time, and leaves it switched off until you turn it on.
- **Not now** brings the offer back after 21 days. **Never** stops it.

## Writing style

**Learn my writing style from sent messages** (`sources.writingStyle`, off by default, and needs Messages or Mail on) has the selected model read your newest sent texts and the subject lines of your sent mail, from the local index, once a day at most.

- It keeps one memory fact that starts with `Writing style:` (tone, length, greetings and sign-offs, punctuation, texts against email). Edit or delete it in Memory; undo works as for any fact. A note that exists is never replaced, so delete it to learn again.
- With no model selected, nothing is read. A model off this Mac reads only the origins that Cloud access allows.
- Draft a reply (`/reply`, or the menu bar item) and the drafting skill use the note when it is there.

## Keeping and deleting

- **Keep source data for** (`sources.retentionDays`, 90 by default; the choices are 30, 90, 180 and 365, and any value from 7 to 730 is accepted). A daily pass removes rows older than that, and people and places not seen since.
- **Delete what these sources collected** clears every index, the people, places and habits learned from them. Sources that are still on start again from the retention period.
- Turning a source off stops its passes. Its rows stay until retention or a delete removes them.
- The index is `~/.rick/sources/sources.sqlite`. Its folder is owner-only and kept out of Spotlight and backups, and nothing in it is synced.

## Settings

Everything is in the `sources` object of `~/.rick/settings.json`:

| Key | Default | Meaning |
|---|---|---|
| `sources.enabled` | `[]` | The sources that are on: `browser`, `messages`, `mail`, `location`, `health` |
| `sources.graph` | false | People and places |
| `sources.habits` | false | Habit routine suggestions |
| `sources.writingStyle` | false | Keep a note on how you write, from sent texts and mail |
| `sources.retentionDays` | 90 | Clamped to 7 to 730 |
| `sources.cloud` | `{}` | Per origin: `ask`, `allowed` or `never`. A missing entry is `ask` |

## Code

- `Packages/RickKit/Sources/RSources/`: `SourcesService` (the pass loop, habits, deletes), `SourceDatabase`, `PersonalGraph`, `BrowserIndexer`, `MessagesIndexer`, `MailIndexer`, `LocationVisits`, `HealthIndexer`, `HabitDetector`, `SourcesSearch`, `SourceTypes`, `SQLiteAccess`.
- `Packages/RickKit/Sources/RHome/SourcesSettings.swift` (settings and cloud rules) and `PersonalSearching.swift` (the types the tool reads).
- `Packages/RickKit/Sources/RTools/PersonalTool.swift`: the `personal` tool.
- `App/Core/SourcesLive.swift`: wiring to Contacts, Calendar and Meetings, and `HabitSuggester`. `App/Core/PersonalAccess.swift`: what a turn may read.
- `App/Views/SourcesSettings.swift`: the Privacy rows and cloud settings.
