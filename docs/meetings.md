# Meetings

Rick can record a call you say yes to, transcribe it on this Mac, and keep a summary, action items and memory offers. Audio is opened only inside a meeting you accepted. Audio, transcripts and summaries are kept in `~/.rick/meetings/`. The summary, action items and memory offers are written by the model you selected, which reads the transcript wherever it runs: on this Mac with Apple's on-device model, at the provider with a cloud model. With no model selected there is no summary. Meetings live in the Meetings subtab of the Routines tab, next to Memory.

```
 detect -> prompt -> record -> transcribe -> summarize
                       |           |             |
              me.m4a / them.m4a   lines     summary, action items, proposed facts
                       \___________|____________/
                                   |
                            meetings.sqlite
                                   |
                  Meetings subtab    meeting_search tool    rick mcp serve
```

## Detection

Any one signal makes a candidate:

1. A call app holds the mic. Core Audio listeners only, no poll. Dedicated call apps (Zoom, Teams, FaceTime, Slack, Discord, Webex and others in `MeetingApps`) prompt on this alone. Browsers are weak: voice search and dictation use the mic too.
2. A calendar event with a meeting link is about to start (from 2 minutes before).
3. A call window is open, read through Accessibility (`CallWindowWatcher`). Without the grant, signals 1 and 2 carry detection.

A browser holding the mic becomes a prompt only when signal 2 or 3 agrees, or when the focused page address is a meeting. `MeetingDetector` takes that address from an optional `focusedURL` closure that defaults to nil; with nothing to read, a browser that holds the mic alone counts after `unreadableFor` (20 s).

```
 candidate --stable 5 s--> prompt --Record--> recording --stop--> transcribing --> summarizing --> done
                              |                  |
                          Not now (this call)    auto-stop: mic released and window closed,
                                                 event ends, 15 min silence, or Stop
 failed from any step keeps the audio and a note
```

The prompt asks every time and does nothing on its own. Not now snoozes that call until the app releases the mic.

## Recording and transcription

- Mic: one lease on the shared voice engine, so dictation is never fought. A device switch rotates the file (`me.2.m4a`) and keeps going.
- Them: a Core Audio process tap on the call app's audio processes, falling back to a global tap that excludes Rick.
- Apple `SpeechAnalyzer`, on device, one analyzer per channel: Me and Them. No per-person labels.
- A Me line that repeats a Them line at nearly the same time is dropped, which handles speakers.
- A meeting left in `recording` or `transcribing` after a crash is finalized at launch.

## After the meeting

1. Summary and action items from the selected model (`MeetingSummarizer` through `SideModel`), chunked when the transcript outgrows its context.
2. "Add N action items to Reminders?" is one approval, then each item is added and keeps its `reminder_id`, which is a routine id for Rick's own reminders (the `rm_` ids from before reminders became routines still resolve) or an Apple Reminders id.
3. Rick proposes memory facts one by one. Each needs its own tap and is saved with the transcript words as its source.

## Tool

`meeting_search` takes `query`, `from`, `to` and returns up to 5 meetings with title, time, summary and the best lines tagged Me or Them. It is a read, and its result is marked as untrusted data. It is not offered on a turn that leaves this Mac. Over `rick mcp serve` every read asks first (`ToolGate.grantHeld`).

The `meetings` tool manages them from chat: `list`, `items` (a meeting's action items, or the open ones across recent meetings), `done` (marks one item done; `undo` reopens it) and `delete`. `delete` always shows a card and cannot be undone. Neither it nor `meeting_search` is offered on a turn that leaves this Mac. `meetings_retention_days` and `meetings_enabled` are settings the `settings` tool handles.

## Settings

| Key | Type | Default | Clamp |
| --- | --- | --- | --- |
| `meetings_enabled` | bool | false | |
| `meetings_retention_days` | int | 14 | 1 to 365 |

Expiry deletes the meeting folder and its rows, summaries and action items included. The schema is in `Packages/RickKit/Sources/RMeetings/MeetingDatabase.swift`.
