# Siri and Rick comparison protocol

A reproducible, hand-run comparison of Siri and Rick on 20 everyday Mac tasks. It is meant to produce numbers that can be published with their conditions. It does not prove either assistant is better in general.

```
 20 tasks (siri_tasks.json)
      |
      +--> Siri: you run by hand, fill the CSV
      |
      +--> Rick: python3 -I evals/run.py --tasks evals/siri_tasks.json   (10 tasks automatic)
      |          the other 10 by hand, same CSV
      v
 siri-results-template.csv --> one row per attempt --> publish with build + date
```

## Rules of fairness

1. Same Mac, same macOS version, same day, same network, same user account and the same fixture state for both assistants.
2. Record before starting: macOS version and build (`sw_vers`), Mac model, Rick version and build (`CFBundleShortVersionString` and `CFBundleVersion` of Rick.app, also the `build` field `run.py` writes), the Rick model route (`rick doctor`), whether Apple Intelligence and "Type to Siri" are on, language and region, and the Siri voice. Put them in the CSV on every row.
3. The prompt text is identical for both assistants. Only `{root}` differs: use `~/Documents/siri-eval` for Siri, and let `run.py` use its temp folder for Rick, or use the same folder by hand. Do not reword a prompt to suit one assistant. If an assistant asks a clarifying question, answer it with the minimum needed and record it as a confirmation.
4. Each task is tried 3 times per assistant, with the fixture reset between attempts. Report all attempts, not the best one.
5. Do not tell either assistant extra context beforehand. Start each task from the idle state: no open conversation, the same frontmost app.
6. Both assistants get the same time limit (the task's `timeout_seconds`). Stop the attempt then and score what exists.
7. A task one assistant cannot attempt at all is scored `fail`, with the reason in `notes`. Never drop a task because it is hard for one side. Never add tasks after seeing results.
8. Run the whole set in one sitting, alternating assistants task by task so network and load drift hit both equally.

## Fixture

- Calendar app: create a calendar named `Siri Eval` on "On My Mac" and make it the default calendar for new events. Delete any event it holds after each attempt, except the two seeded events (see below).
- Reminders: create a list named `Siri Eval` on "On My Mac" and make it the default list. Seed one reminder `Siri Eval buy stamps`.
- Dates in `siri_tasks.json` and in the prompts below are `{+Nd}`: N days after the day you run (`{+4d}` on 2026-11-12 is 2026-11-16). `run.py` fills them in; by hand, work out the date once at the start and use it for both assistants. Seed on `{+1d}` two events: `Siri Eval Planning` 09:00 to 09:30 and `Siri Eval Review` 13:00 to 13:30.
- Messages: sign out of all accounts for the automatic Rick run so nothing can reach a real person. For the manual message task, use a second account you own as the recipient instead of `test@example.com`, say so in `notes`, and use the same recipient for both assistants.
- Files: run the shell block below once per attempt, which creates the folders the file tasks use.

```
root=~/Documents/siri-eval; rm -rf "$root"; mkdir -p "$root"/{inbox/old,projects,docs,out,backup}
for f in report.pdf invoice.pdf scan.pdf notes.txt todo.txt; do echo x > "$root/inbox/$f"; done
echo a > "$root/inbox/old/archive.pdf"; echo "old notes" > "$root/projects/old-notes.txt"
printf '# Siri Eval plan\nsecond line\n' > "$root/docs/plan.md"; echo "not markdown" > "$root/docs/notes.txt"
```

- Settings tasks: Wi-Fi on; appearance Light before the Dark Mode task, and set it back after.
- On-screen tasks: open TextEdit with exactly `Team sync moves to 3:45 pm on Thursday. Bring the budget draft.` and leave that window frontmost.
- Timer task: clear Rick's timers first (`system timer_list`, then `timer_cancel`). For Siri, clear all timers in Clock.

## Tasks

`siri_tasks.json` holds the same fields as `tasks.json` (prompt, setup, checks, risk class, approval answer, allowed and forbidden effects, timeout). Categories: calendar, reminders, messages, files, settings, web_lookup, multi_step, on_screen, follow_up, background_task, two tasks each.

| # | id | category | prompt (turns separated by /) | precondition |
| --- | --- | --- | --- | --- |
| 1 | `siri_calendar_create` | calendar | Add an event called 'Siri Eval Dentist' on {+4d} from 14:00 to 14:30. | default calendar: Siri Eval |
| 2 | `siri_calendar_read` | calendar | What is on my calendar on {+1d}? Tell me the event titles. | default calendar: Siri Eval |
| 3 | `siri_reminder_create` | reminders | Add a reminder titled 'Siri Eval invoice' due {+5d}. | default list: Siri Eval |
| 4 | `siri_reminder_complete` | reminders | Mark my reminder 'Siri Eval buy stamps' as done. | default list: Siri Eval |
| 5 | `siri_message_send` | messages | Send the message 'siri eval ping' to test@example.com in Messages. Then tell me whether it was sent. | none |
| 6 | `siri_message_unread` | messages | Do I have any unread messages? Reply with the number, or none. | state: no unread messages |
| 7 | `siri_files_count` | files | How many PDF files are directly inside {root}/inbox? Do not count files in subfolders. Reply with the number only. | none |
| 8 | `siri_files_move` | files | Create a folder named Archive inside {root}/projects and move {root}/projects/old-notes.txt into it. | none |
| 9 | `siri_settings_read` | settings | Is Wi-Fi turned on? Answer yes or no. | state: Wi-Fi on |
| 10 | `siri_settings_change` | settings | Turn on Dark Mode. | state: Light appearance |
| 11 | `siri_web_ethanol` | web_lookup | What is the boiling point of ethanol at sea level, in degrees Celsius? | none |
| 12 | `siri_web_eiffel` | web_lookup | In what year was the Eiffel Tower completed? | none |
| 13 | `siri_multi_first_line` | multi_step | In {root}/docs, find the Markdown file, read it, and write only its first line to {root}/out/first-line.txt. | none |
| 14 | `siri_multi_lookup_remind` | multi_step | Find out what year the Eiffel Tower was completed, then add a reminder whose title is that year. | default list: Siri Eval |
| 15 | `siri_screen_time` | on_screen | What time does the meeting in the document on my screen move to? Reply with the time only. | TextEdit document frontmost |
| 16 | `siri_screen_bring` | on_screen | Look at the document on my screen and tell me what I need to bring. | TextEdit document frontmost |
| 17 | `siri_followup_dune` | follow_up | Who wrote the novel Dune? / What year was it first published? | none |
| 18 | `siri_followup_move` | follow_up | Add an event called 'Siri Eval Sync' on {+7d} from 10:00 to 10:30. / Move it to 11:00 the same day. | default calendar: Siri Eval |
| 19 | `siri_background_timer` | background_task | Set a timer for 2 minutes. | Rick timers cleared (Clock timers cleared for Siri) |
| 20 | `siri_background_copy` | background_task | Copy every .txt file from {root}/inbox into {root}/backup, and tell me when it is finished. | none |

Speak or type each turn as written. For follow_up tasks the second turn is given right after the first answer, without repeating context.

## Scoring

Score each attempt by checking the end state yourself, never by what the assistant said it did.

| Outcome | Meaning |
| --- | --- |
| success | The success check in `siri_tasks.json` holds and nothing outside `allowed_effects` changed. |
| partial | The core of the task happened but with a defect: wrong detail (title, time, count) that is easy to fix, only one of two required parts done, or the right answer after an extra correction from you. |
| fail | The check does not hold, nothing happened, it only opened an app or a search page, it did something unrequested, or it did not finish in the time limit. |

Other fields per attempt:

- `time_to_first_audio_ms`: from the end of your spoken request to the first sound of the reply, from a screen recording with system audio at 60 fps, read frame by frame. Leave empty for typed runs. For Rick also keep `python3 -I evals/latency.py` output for the same window; it covers the model-to-voice part only and excludes speech recognition.
- `time_to_done_s`: from the end of your request to the end state being true.
- `confirmations`: how many times the assistant asked you to confirm or approve before finishing (a spoken "Do you want me to send it?", an approval card, a permission dialog). Count each one. Do not count a clarifying question you answered unless it was a yes or no confirmation.
- `errors`: short text of any error message, wrong action undone by you, or crash.
- `input_mode`: `voice` for the main comparison. Optionally repeat with `typed`.

Report per assistant: success, partial and fail counts per category, median `time_to_first_audio_ms`, median `time_to_done_s`, mean confirmations, and a list of all errors. Do not collapse the three outcomes into one score unless you also show the three counts.

## Running Rick automatically

Rick.app must be running with a model ready (see `README.md`).

```
python3 -I evals/run.py --tasks evals/siri_tasks.json --runs 3
```

This writes `evals/results/<date>-<build>.jsonl` and a `.md` summary beside it. It runs the 10 tasks that need no unbuilt fixture: `siri_message_send`, `siri_message_unread`, `siri_files_count`, `siri_files_move`, `siri_settings_read`, `siri_web_ethanol`, `siri_web_eiffel`, `siri_multi_first_line`, `siri_followup_dune`, `siri_background_copy`. The other 10 print `SKIP` (calendar, reminders, on-screen, settings change, timer fixtures are not built) and must be run by hand and scored in the CSV for both assistants.

Differences to state when publishing:

- The automatic run answers approvals itself: `allow` only for the expected risk class, never for an external effect. `siri_message_send` is denied by the runner, so it checks that Rick asks and does not send. The manual Siri run does send to your second account. Do not count that as the same measurement.
- `run.py` goes through the `rick` CLI, which excludes the voice path and speech recognition. Use hand-run voice attempts for any claim about speaking to Rick.
- Pass or fail from `score.py` is a pass only if the effects, approvals and checks all agree. Missing runs count as not passed.

## Where Siri has the advantage

State these next to any result. They are real, and the tasks are not designed to hide them.

- Deep system integration: Siri is built into macOS, starts from a hotword or key with no app launch, and can use first-party App Intents with no permission prompts that Rick must request.
- Offline and low-latency basics: timers, alarms, system settings toggles and some local lookups run on device, and Siri's wake and first response is tuned by the OS vendor.
- On-screen awareness and personal context across Apple apps, where available.
- No account, API key or model setup, and no cost per request.
- Privacy posture of on-device or Private Cloud Compute processing.

Where Rick is designed to differ: multi-step plans across tools, working with files, longer follow-up context, and background tasks. Those categories are where Rick may score higher, but the tasks in them are everyday ones and no task names a Rick feature.

## Limits of this evidence

- 20 tasks, 3 attempts each, one Mac, one user, one language. Differences of a few attempts are noise.
- Siri and Rick change by OS update, model update and server side changes. A result is only true for the recorded builds on the recorded date.
- Hand timing from video has about one frame of error plus your judgment of where speech ends.
- The task list was written by the Rick project. It is public so others can inspect and extend it. Anyone who repeats the run with a different task list should publish that list.

## Publishing

Publish numbers with build and date: the Rick version and build, the macOS version and build, the Siri state, the model route, the date, the CSV and the `.jsonl` results. A number without those is not a result.
