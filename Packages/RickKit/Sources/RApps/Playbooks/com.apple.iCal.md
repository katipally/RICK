---
app: Calendar
bundle: com.apple.iCal
words: calendar, calendars, event, events, invite, invitee, recurring, alarm
---
Routes, in order: the calendar tool (list, search, create, update, delete events, with calendar, location, notes, allDay), then the automation tool on com.apple.iCal for what the tool lacks, then the driver tools. Use calendar first for anything it covers; reminders is a separate tool.
The tool does not cover these, so use a script:
- Repeat an event: `set recurrence of ev to "FREQ=WEEKLY;COUNT=4"` (an iCalendar RRULE text; read it back to check). Find ev by the id from calendar list: `first event of calendar "X" whose uid is "..."`.
- Reminder alarm before an event: `make new display alarm at end of display alarms of ev with properties {trigger interval:-15}` (minutes, negative is before).
- Invite someone: `make new attendee at end of attendees of ev with properties {email:"a@b.com"}`. Attendees have display name, email and participation status.
- Make a calendar: `create calendar with name "X"`.
- Refresh: `reload calendars`.
- Show a day or view: `view calendar at date "..."`, `switch view to week view` (also day view, month view).
Event properties: summary, start date, end date, allday event, location, description, url, status, recurrence, uid.
Goals:
- Add or change an event: calendar create or update; without the calendar tool, app run create-event, or update-event with the id. done_when none needed; list the day to confirm.
- Check a day: calendar list with start and end.
- Add an alarm, invitee or repeat: calendar create, then the script above on the new id.
Pitfalls:
- Invitees receive real invitations when the event is saved; invite only people the user named.
- A calendar with `writable` false cannot take events; pick another.
- Scripts that loop every event are slow; always filter with whose.
- automation_not_granted: Rick shows the user a card to allow it; tell them, or use the driver tools.
