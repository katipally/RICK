#!/bin/zsh
# Sample data for the iOS UI smoke tests (iOSUITests/RickScreens.swift): chats, a Mac presence, Mac work, an approval, watches, a reminder and memory.
# Writes only into the app container of a simulator, never real data. The app must have launched once so the schema exists.
# Usage: ios-seed.sh [-d DEVICE] [--due-in MINUTES[:TITLE]]... [seed [low|resolved|long] | empty]
#   -d DEVICE   simulator UDID or name (default: the booted one)
#   --due-in    seed only: adds a one-time reminder due MINUTES from now (a whole number, TITLE defaults to Reminder); repeat it for more
#   seed        default; low: the pending approval is low risk; resolved: it was allowed 100 minutes ago; long: adds 2000 more messages to the main chat
#   empty       clears the rows and memory files so the empty states show
# The app is terminated first; relaunch it afterwards. Also persists `RickSync off` in the app's defaults, so a launch the tests did not start stays offline.
# Run the suite (iPhone, sample data):
#   scripts/ios-seed.sh && xcodebuild test -project Rick.xcodeproj -scheme RickIOS -destination "id=<UDID>" -only-testing:RickIOSUITests CODE_SIGNING_ALLOWED=NO
# Add TEST_RUNNER_RICK_SHOTS=<folder> to also write the screenshots there, TEST_RUNNER_RICK_SUFFIX=<text> to tell runs apart.
set -euo pipefail
zparseopts -D -E d:=device -due-in+:=dues
U=${device[2]:-booted}
mode=${1:-seed}
variant=${2:-}
B=com.katipally.rick.ios
xcrun simctl terminate "$U" "$B" 2>/dev/null || true
DATA="$(xcrun simctl get_app_container "$U" "$B" data)"
ROOT="$DATA/Library/Application Support/Rick"
DB="$ROOT/data/rick.sqlite"
PL="$DATA/Library/Preferences/$B.plist"
[[ -f $DB ]] || { echo "no database at $DB: launch the app once first" >&2; exit 1; }
# The system relaunches the app by itself after a reinstall (its Live Activity), with no launch arguments, and unsigned sync traps in CloudKit.
xcrun simctl spawn "$U" defaults write "$B" RickSync off
forget() { for k in rick.appearance rick.accent rick.draft.main rick.draft.seg-main; do /usr/libexec/PlistBuddy -c "Delete :$k" "$PL" 2>/dev/null || true; done; }

if [[ $mode == empty ]]; then
  sqlite3 "$DB" "DELETE FROM message; DELETE FROM segment; DELETE FROM session; DELETE FROM mac_step; DELETE FROM mac_task; DELETE FROM approval_prompt; DELETE FROM presence; DELETE FROM agenda;"
  rm -rf "$ROOT/memory" "$ROOT/settings.json"
  forget
  echo emptied
  exit 0
fi
[[ $mode == seed ]] || { echo "usage: ios-seed.sh [-d DEVICE] [--due-in MINUTES[:TITLE]]... [seed [low|resolved|long] | empty]" >&2; exit 2; }

sqlite3 "$DB" <<'SQL'
PRAGMA foreign_keys=ON;
DELETE FROM message; DELETE FROM segment; DELETE FROM session; DELETE FROM mac_step; DELETE FROM mac_task; DELETE FROM approval_prompt; DELETE FROM presence; DELETE FROM agenda;
INSERT INTO session (id, created_at) VALUES ('s-1', datetime('now','-3 days'));
INSERT INTO segment (id, session_id, started_at, title, preview, message_count, last_activity_at, source, day, side) VALUES
 ('seg-main', 's-1', datetime('now','-2 hours'), NULL, 'Here is the plan', 6, datetime('now','-5 minutes'), 'phone', date('now','localtime'), 0),
 ('seg-side1', 's-1', datetime('now','-1 days'), 'Trip to Lisbon', 'Flights are cheapest in March', 2, datetime('now','-1 days'), 'phone', NULL, 1),
 ('seg-side2', 's-1', datetime('now','-4 days'), 'Gift ideas', 'A ceramic set', 2, datetime('now','-4 days'), 'phone', NULL, 1);
INSERT INTO message (id, segment_id, seq, role, status, content_json, created_at, kind) VALUES
 ('m1','seg-main',1,'user','complete','[{"text":{"_0":"Can you pull together the October invoices and send them to accounts?"}}]',datetime('now','-190 minutes'),'chat'),
 ('m2','seg-main',2,'assistant','complete','[{"text":{"_0":"On it. I will export them on your Mac and ask you before sending anything."}}]',datetime('now','-189 minutes'),'chat'),
 ('m3','seg-main',3,'user','complete','[{"text":{"_0":"Also, what should I check before I send? Keep it short."}}]',datetime('now','-30 minutes'),'chat'),
 ('m4','seg-main',4,'assistant','complete','[{"text":{"_0":"## Before you send\n\nA quick checklist:\n\n- **Totals** match the ledger\n- Every invoice has a *PDF* attached\n- The recipient is `accounts@example.com`\n\n1. Open the folder\n2. Skim the totals\n\n> Nothing leaves your Mac without your approval.\n\n```swift\nlet total = invoices.reduce(0, +)\n```\n\nSee [the guide](https://example.com) for more."}}]',datetime('now','-29 minutes'),'chat'),
 ('m5','seg-main',5,'user','complete','[{"text":{"_0":"Write me a long summary of everything we have discussed so far about invoices, the folder layout, the recipients, the schedule, and what could go wrong, because I want to read it on the train tomorrow and decide whether we should change the process. Include the dates, the amounts, the risks, the people involved, and a recommendation at the end, and keep going for a while so this message wraps over many lines on a narrow screen."}}]',datetime('now','-20 minutes'),'chat'),
 ('m6','seg-main',6,'assistant','complete','[{"text":{"_0":"Here is the plan: export, review, send. I will keep you posted as the Mac works."}},{"tool":{"_0":{"id":"c1","name":"mac","argument":"Export October invoices to a PDF folder","status":"done","result":"task:t-demo"}}}]',datetime('now','-5 minutes'),'chat'),
 ('m7','seg-main',7,'assistant','complete','[{"tool":{"_0":{"id":"task-report:t-old","name":"mac","argument":"Backed up the Documents folder. 214 files, 1.2 GB.","status":"done","result":"Finished in 6 minutes."}}}]',datetime('now','-3 minutes'),'chat'),
 ('n1','seg-side1',1,'user','complete','[{"text":{"_0":"When are flights to Lisbon cheapest?"}}]',datetime('now','-1 days'),'chat'),
 ('n2','seg-side1',2,'assistant','complete','[{"text":{"_0":"Flights are cheapest in March."}}]',datetime('now','-1 days'),'chat'),
 ('g1','seg-side2',1,'user','complete','[{"text":{"_0":"Gift ideas for a friend who cooks?"}}]',datetime('now','-4 days'),'chat'),
 ('g2','seg-side2',2,'assistant','complete','[{"text":{"_0":"A ceramic set."}}]',datetime('now','-4 days'),'chat');
INSERT INTO presence (device, name, platform, state, plugged, holding, low_power, lid_helper, stay_reachable, lid_awake, lid_wanted, hold_release, active_task, heartbeat_at, app_version)
 VALUES ('mac-1', 'Yash''s MacBook', 'mac', 'online', 1, 0, 0, 0, 0, 0, 0, NULL, 't-demo', strftime('%Y-%m-%d %H:%M:%f','now','-10 seconds'), '0.2.0');
INSERT INTO mac_task (id, origin, conversation, goal, done_when, title, state, claimed_by, engine_task, progress, step_count, cancel_requested, created_at, updated_at)
 VALUES ('t-demo', 'phone', 'seg-main', 'Export October invoices to a PDF folder', 'A PDF per invoice exists in Invoices', 'Invoice summary for October', 'running', 'mac-1', 'e-1', 'Exporting attachments', 3, 0,
         strftime('%Y-%m-%d %H:%M:%f','now','-4 minutes'), strftime('%Y-%m-%d %H:%M:%f','now','-10 seconds'));
INSERT INTO mac_step (task_id, n, kind, title, detail, status, ms, at) VALUES
 ('t-demo', 1, 'tool', 'Opened Mail', NULL, 'ok', 820, strftime('%Y-%m-%d %H:%M:%f','now','-3 minutes')),
 ('t-demo', 2, 'tool', 'Searched for invoices', 'Found 12', 'ok', 1400, strftime('%Y-%m-%d %H:%M:%f','now','-2 minutes')),
 ('t-demo', 3, 'tool', 'Exporting attachments', NULL, 'running', NULL, strftime('%Y-%m-%d %H:%M:%f','now','-30 seconds'));
INSERT INTO approval_prompt (id, task_id, tool, action, summary, truncated, risk, shown_risk, device, device_name, expires_at, created_at, state)
 VALUES ('a-demo', 't-demo', 'mail', 'send', 'To: accounts@example.com. Subject: October invoices. 12 attachments.', 0, 'externalEffect', NULL, 'mac-1', 'Yash''s MacBook',
         strftime('%Y-%m-%d %H:%M:%f','now','+9 minutes'), strftime('%Y-%m-%d %H:%M:%f','now','-1 minutes'), 'pending');
INSERT INTO agenda (id, kind, title, note, cadence_json, zone, status, next_at, outcome, outcome_note, outcome_at, cost_usd, created_at, updated_at) VALUES
 ('r-1', 'watch', 'Morning brief', 'Summarize my day and anything urgent.', '{"daily":{"hour":8,"minute":0,"weekdays":[]}}', 'Europe/Lisbon', 'open', datetime('now','+10 hours'), 'progress', 'One urgent mail from accounts.', datetime('now','-14 hours'), 0.04, datetime('now','-5 days'), datetime('now','-5 days')),
 ('r-2', 'watch', 'Check disk space', 'Tell me if the disk is nearly full.', '{"every":{"seconds":86400}}', NULL, 'paused', NULL, NULL, NULL, NULL, 0, datetime('now','-3 days'), datetime('now','-3 days')),
 ('r-3', 'reminder', 'Call the dentist', 'Move the Friday appointment.', '{"daily":{"hour":17,"minute":0,"weekdays":[]}}', NULL, 'open', datetime('now','+5 hours'), NULL, NULL, NULL, 0, datetime('now','-1 days'), datetime('now','-1 days'));
SQL
case "$variant" in
  low) sqlite3 "$DB" "UPDATE approval_prompt SET risk='reversibleWrite' WHERE id='a-demo'";;
  long) sqlite3 "$DB" "WITH RECURSIVE n(i) AS (SELECT 8 UNION ALL SELECT i+1 FROM n WHERE i < 2007)
INSERT INTO message (id, segment_id, seq, role, status, content_json, created_at, kind)
SELECT 'L'||i, 'seg-main', i, CASE WHEN i % 2 = 0 THEN 'assistant' ELSE 'user' END, 'complete',
 '[{\"text\":{\"_0\":\"Message '||i||'. '||CASE WHEN i % 2 = 0 THEN 'Here is a reply with some **markdown**, a list:\\n\\n- first point\\n- second point\\n\\nand a longer closing paragraph so rows have real height when they wrap on a narrow phone screen.' ELSE 'A question that is a sentence or two long.' END||'\"}}]',
 datetime('now','-'||(2100-i)||' seconds'), 'chat' FROM n;
UPDATE segment SET message_count = (SELECT COUNT(*) FROM message WHERE segment_id='seg-main') WHERE id='seg-main';";;
  resolved) sqlite3 "$DB" "UPDATE approval_prompt SET state='allowed', decision='allow', decided_by='This iPhone', created_at=strftime('%Y-%m-%d %H:%M:%f','now','-100 minutes'), decided_at=strftime('%Y-%m-%d %H:%M:%f','now','-99 minutes'), expires_at=strftime('%Y-%m-%d %H:%M:%f','now','-90 minutes') WHERE id='a-demo'";;
esac
for spec in ${dues:#--due-in}; do
  minutes=${spec%%:*}
  [[ $minutes == <-> ]] || { echo "--due-in takes whole minutes, got '$minutes'" >&2; exit 2; }
  title=Reminder; [[ $spec == *:* ]] && title=${spec#*:}
  q=\'
  at="$(sqlite3 "$DB" "SELECT strftime('%Y-%m-%d %H:%M:%f','now','+$minutes minutes')")"
  sqlite3 "$DB" "INSERT INTO agenda (id, kind, title, note, cadence_json, status, next_at, created_at, updated_at) VALUES ('r-due-$RANDOM', 'reminder', '${title//$q/$q$q}', '', '{\"once\":{\"_0\":\"${at[1,10]}T${at[12,19]}Z\"}}', 'open', '$at', strftime('%Y-%m-%d %H:%M:%f','now'), strftime('%Y-%m-%d %H:%M:%f','now'))"
done
rm -f "$ROOT/settings.json"
mkdir -p "$ROOT/memory/lessons"
f() { printf -- '---\ncreated: %s\nsource: "%s"\n%b---\n%s\n' "$(date -u -v-$2d +%Y-%m-%dT%H:%M:%SZ)" "$3" "$4" "$5" > "$ROOT/memory/$1.md"; }
printf -- '- Name: Yash\n- Lives in: Lisbon\n- Works on: Rick\n- Likes: short answers\n' > "$ROOT/memory/profile.md"
f likes-coffee 9 "I love espresso" "origin: chat\n" "Likes espresso, no sugar."
f lisbon-trip 8 "Going to Lisbon in March" "origin: chat\nkind: plan\non: 2027-03-12\n" "Trip to Lisbon in March."
f dentist 5 "Dentist on Friday" "origin: chat\nkind: event\non: 2026-12-04\n" "Dentist appointment on Friday at 9."
f bike 20 "I own a Brompton" "origin: chat\nkind: possession\n" "Owns a Brompton folding bike."
f prefers-dark 15 "dark mode always" "origin: chat\nkind: preference\n" "Prefers dark mode everywhere."
printf -- '---\ncreated: %s\nsource: "Rick said done"\ndid: "Said the export was done before checking the folder"\norigin: chat\n---\nCheck that the output exists before saying a task is done.\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$ROOT/memory/lessons/verify-output.md"
forget
echo seeded
