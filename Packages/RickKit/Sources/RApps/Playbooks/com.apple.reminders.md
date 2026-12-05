---
app: Reminders
bundle: com.apple.reminders
words: reminders, reminder, remind, todo, todos, checklist
---
Routes, in order: the reminders tool (list, search, create, update, delete, with due, list, notes, done), then the automation tool on com.apple.reminders, then the driver tools. Calendar events are a separate tool.
Goals:
- Add a reminder: reminders create with title, due ("tomorrow 9am", ISO 8601), list, notes. List it back by query to confirm.
- See what is due: reminders list with due and end for a range; omit both for all open.
- Complete one: reminders update with id from list and done true.
- Delete one: reminders delete with id.
- Reminder in a named list: pass list with the exact list name; get names with script `get name of every list`.
- Flag, priority or all-day: script `set flagged of (first reminder whose id is "X") to true`; priority is a number property.
- Show one in the app: script `show reminder id "X"` (the dictionary command is show).
Scriptable terms (sdef): application has default account, default list, and elements account, list, reminder. Reminder properties: name, id, body, completed, completion date, due date, allday due date, remind me date, priority, flagged. List properties: name, color, emblem.
Pitfalls:
- A reminder with no due date never fires an alert; ask if the user wants a time.
- Subtasks and tags are not in the dictionary; do them with the driver tools only if asked.
- Scripts that loop every reminder are slow; filter with whose.
- The x-apple-reminderkit scheme is internal; do not open it.
- automation_not_granted means per-app control of Reminders is off: Rick shows the user a card to allow it; tell them, or use the driver tools on Reminders.
