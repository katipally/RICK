# Rick home

Everything Rick keeps on disk lives in `~/.rick`. Set `RICK_HOME` to use another folder (the tests do). The folder and its main subfolders are owner-only (0700) and are tightened at every launch; `settings.json` and `mcp.json` are written 0600. Log lines show only fixed text, numbers and values a call site marks public: other interpolated values are written as `<private>`, and a public URL loses its query and fragment.

```
~/.rick/
  settings.json        preferences (pretty-printed, sorted keys, hand-editable)
  agents.json          named agents; agents/<id>/ is each one's folder, jobs/<task id>/ a long job's goal and notes
  mcp.json             {"mcpServers": {...}}, same shape as Claude Desktop and Claude Code
  skills/<name>/SKILL.md
  memory/              one markdown file per remembered fact (a forgotten one stays 90 days as an empty tombstone naming the device and reason), profile.md for About you, lessons/ for rules kept from corrections; .journal/ keeps undo copies
  models/phonon/       the natural voice, downloaded once when Push to talk is on; delete it to remove the voice (it comes back while Push to talk is on)
  logs/                rick.log (rotates to rick.log.1 past about 5 MB)
  logs/diagnostics/    crash and hang reports from macOS, newest 20, local only
  data/rick.sqlite     conversations
  data/usage.json      tokens used per day
  data/attachments/    images from chats, named by SHA-256
  history/             readable JSONL copy of every chat, one file per chat (read-only output)
  browser/clean/       the profile of the Chrome window the browse tool opens when Chrome is chosen; sign-ins you type there persist
  browser/webkit-cookies.json  a backup of Rick's own browser's cookies, which WebKit's tracking prevention can drop; owner-only, excluded from backups
  browser/real/        login copy, only while Settings → Privacy → Use a copy of my browser logins is on
  run/browser/         the bridge socket and pairing token for the browser extension; owner-only
  sources/             personal sources index, sources.sqlite; see docs/sources.md
  apps/                command line maps for apps (<bundle id>.json); versions/ keeps the 3 versions before each
  spend.json           dollars spent per month: total, background and per watch
  prices.json          optional, your own prices per million tokens; wins over the bundled table
  backups/<yyyyMMdd-HHmmss>-<reason>/  rick.sqlite, settings.json, memory/, usage.json and spend.json; daily (newest 7 kept), by hand, before a restore or before a format upgrade
```

## Prompt and memory

Rick's own prompt is one fixed text, the same for every model and window and byte-identical on every turn of a chat (about 1,550 words), so a provider's prompt cache holds; how to drive apps arrives once per chat with the first message about the desktop, how to call each tool lives in that tool's description, and the time and screen hints ride with your latest message. The `memory` tool (`save`, `search`, `delete`, `profile`) keeps facts in `~/.rick/memory`, each file holding the fact, the message you wrote when you asked, its status (tentative, learned or confirmed), whether it is pinned, and the date. A save, a profile change and a delete ask first, except that a save or profile change goes through without a card when your own message asks Rick to remember. Secrets (keys, tokens, passwords, card numbers) are refused, and every change is journaled so it can be undone. Every turn carries an always-on block: About you and how Rick works (up to 4,000 characters, written by you), then **Always in mind**, the facts you said or confirmed plus pinned ones (up to 6,000 characters), at most 10,000 characters together or 6% of a small model's window. The block is taken once per stretch of chat and retaken only when older turns are folded or you edit memory; changes in between ride with your latest message, so the prompt cache holds. Each message adds the other facts and lessons it matches. Details: [Memory](memory.md). You can edit or delete the files by hand; a file Rick cannot read is skipped and left alone. A forgotten fact is also removed from the "Used memory" notes of past replies.

## Settings files

`settings.json` and `mcp.json` reload while Rick runs, including after an editor replaces the file. Missing keys use defaults and unknown top-level keys are preserved when Rick rewrites the file, except a fixed set of retired keys (`wake_word`, `meetings_enabled`, `meetings_retention_days`, `curtain_mode`, `telegram_enabled`, `cursor_companion`, `session_gap_minutes`, `day_start_hour`, `sensitive_apps`, `dictation`, `proactive.routines`, `sources.habits`), which are dropped at the next write; the file is never rewritten at launch just for that. The custom instructions editor in Settings follows hand edits; with unsaved changes it shows a **Reload** notice instead. If an edit is not valid, Rick keeps the last good version, shows the error in Settings, and does not overwrite your file until it parses again. Per-device interface state (chat height) stays in `UserDefaults`.
