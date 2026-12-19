# Features

A map of what Rick does. Each section is short and points to the page with the full behavior.

## Chat in the notch

Hover or click the notch, or choose **Open Rick** from the **Rick** menu. See [The notch and chat panel](notch-and-chat.md) and the [Settings tour](settings.md).

## Models

One selected model: Apple's on-device model, Apple's Private Cloud Compute, or your own key. See [Brains and models](brains.md).

## Computer use

Rick sees and controls any Mac app through a built-in driver, with approvals at every decision point. See [Computer use](computer-use.md), [Approvals and the shell sandbox](approvals.md), [Browser](browser.md) and [Tools](tools.md).

## Stop Everything

**Stop Everything** ends all of Rick's activity at once: the reply being written, speech, background tasks (for good, so none resume), sub-agents, MCP servers, the browser Rick opened and stay-awake. Press **Command-Escape** from any app, choose **Stop Everything** in the menu bar menu or the Rick Tools menu, press **Stop all** above the background tasks in the notch (or Stop in the notch when only background work is running), say “stop everything” or “emergency stop”, or run `rick stop --all`. A plain “stop” still ends only the chat reply. Quitting Rick keeps tasks resumable; if a quit stalls past 5 seconds, agents, MCP servers and the browser are killed.

## Siri, Shortcuts and Spotlight

Rick offers App Intents (Ask Rick, Give Rick a Task, Stop Everything in Rick, Open Rick) with spoken phrases, usable from Siri, Shortcuts and Spotlight; see [Rick and Siri](siri.md). **Suggest things to remember** (on by default) offers a **Remember** chip after a reply when you stated a lasting fact about yourself, and **Learn automatically** (on by default) saves the low-stakes ones without asking, each with an Undo. Both read only your own words, on this Mac; sensitive facts still wait for Yes. See [Memory](memory.md).

## Suggestions and the brief

**Suggestions.** Rick can offer something unprompted (a reminder coming due, a promise, a follow-up, a side chat, an update from something it watches) as a compact pill under the closed notch with an icon, the title and a cross that means Not now; tap it to open a card in the panel with the details, the offered buttons, Hide, Not now (asks again in a few hours) and Never for this (saved, and blocks that item for good), and "N more waiting" when others queue behind it. One owner, `ProactiveCenter`, decides every one: **Settings → General → Proactive** sets whether Rick speaks up and how often (Low, Normal or High: a soft daily budget and a confidence bar; the switch is Off), quiet hours, with the sources that may speak under its Advanced. Urgent items break through the limits but never in a fullscreen app, while the notch is open, while you type to Rick or during a macOS Focus: they wait for the next calm moment. Quiet days show nothing. A suggestion also posts a notification (Yes, Not now) only when notifications are already allowed and no notch can show the pill. Stop Everything clears pending suggestions, and the master switch silences all of them. When Voice is ready, a reminder or follow-up pill that the rules let through is also read aloud, one short line (its title), at the next quiet moment; memory, side chat, watch, calendar and promise pills are never spoken, and a held-back item is not either (`SpokenProactive`, fired by `ProactiveCenter.onShown`). Rules, numbers and the decision flow are in [Proactive](proactive.md).

**Brief on demand.** Say "brief me" and Rick reads your day in code with no model: today's events, due and overdue reminders, loose ends from yesterday (promises and open loops from your screen, tasks that need you), follow-ups, what Rick noticed but held back (left out when the chat runs on a cloud model), then a line of yesterday's screen time. Rick does not post one on its own. See [Proactive](proactive.md).

## Personal sources

Rick can learn from your browser history, Messages, Mail and the places you stay at. Each source is off until you turn it on under **Settings → Privacy**, where every source shows its status and the permission it needs. Everything is indexed locally in `~/.rick/sources`, and a cloud model reads a source only when you allow that source. Design and retention: [Personal sources](sources.md).

## Delegate mode

Hand Rick a long job (`task`) and carry on: it works in the background and interrupts you only for a decision or when it is done. Design: [Delegate mode](delegate.md).

Name an agent (a base role plus its own prompt, tools, memory and folder) by chatting, and run tasks as it. A long job goes on in bounded turns from a pinned goal note, survives a restart, and stops at a wall-time ceiling (Settings, default 30 min). Design: [Delegate mode](delegate.md).

- **Inbox.** Chats → Tasks lists delegated work under **Needs you** (approvals you can Approve or Deny in place, questions you can answer), **Running** (live status line, plan progress, elapsed time, Stop, Take over) and **Done** (Resume with a fresh observation). **Open** shows the plan, a timeline of what happened, the result and, for a task using apps on this Mac, a live view of its window (a still every couple of seconds, only while the detail is open).
- **Notifications.** A background task posts a notification only when it needs a decision (Approve and Deny on the banner for low-risk approvals, Reply for a question) or when it ends. Permission is requested when the first background task starts. A chat turn never posts one, and Focus and Do Not Disturb are the system's to apply.
- **Role crew.** `task` with op `crew` starts up to 4 helpers on one goal (a helper waits for a free slot when Working at once is full), one each for Research (read-only), Mail (sends still ask), Mac and Coder (Claude Code or Codex, in a folder you choose). The inbox shows "N helpers working", their reports are checked against their briefs, and one merged result is posted to the chat that started it. Design: [Delegate mode](delegate.md).
- **Notes in the chat.** When a task finishes, fails or asks you something, Rick writes a short note into the chat that started it (**Task done**, **Task failed** or **Task asks**), so the result is there after the banner is gone. A stopped task writes none. Design: [Delegate mode](delegate.md).
- **Take over.** **Take over** pauses a task at the next step and shows **You have control**; **Hand back** lets Rick look at the screen again before it acts. Using the keyboard or mouse while Rick acts pauses it the same way.
- **Sentinel** (Settings → Privacy → Advanced). `sentinel_mode` is `background` (default), `all` or `off`. In `background`, a task or watch that reaches a website you have not allowed (`web` fetch, `browse` open, an HTTP MCP server, or a shell command with an `http(s)` address or `curl`/`wget` host) asks first, and **Allow this domain** remembers it in `sentinel_allow`; `sentinel_block` always refuses. A domain covers its subdomains. Watches decline anything not allowed. Auto approval mode skips the question but still honours the block list.
- **Show Rick how.** **Show Rick How…** in the menu bar records the apps you open, what you click (role and name), menu choices, typed text, shortcuts and page addresses, never password fields. A bar shows the recording with Stop, and the menu item reads **Stop Showing Rick** while it records. Rick drafts a `SKILL.md` for you to edit and save to `~/.rick/skills/<name>/`. Typing needs Input Monitoring; without it clicks and menus still record. Stop Everything discards a recording. A saved skill can be replayed from Connections, Skills (or by asking Rick): it finds each control by name, checks every step and stops where something does not match.

The **Tasks** filter of the Chats list shows the latest saved goals, live coarse progress, attempt counts, worker reports and completion reviews. Resumable tasks have an explicit Resume with fresh observation action. It dispatches the exact checkpoint ID directly to a new bounded worker rather than asking a parent model to reinterpret the task. The original goal is loaded from the journal; the current chat is not worker context. Resume is disabled while a response runs or a draft/attachments would be displaced. Live tool rows, Stop and per-turn app approvals remain active. Completed tasks cannot replay through Resume or Retry.

## Watches and background work

Memory graphs are excluded. Watches run as unattended tasks that read and draft only, deny whatever needs an approval and never write memory. A watch can carry a code check (a page address or a file on this Mac): the model runs only when the page's readable text or the file changed, and a quiet run costs no tokens. Every run ends with the model reporting no change, progress, done, blocked or needs attention; Rick pings once per matter, holds pings in quiet hours and while you are busy, and caps them per day by **How often** (3, 6 or 12). Bounded `desktop_worker` runs and the driver's app tools are built in (see [Computer use](computer-use.md)). Inference and screenshot interpretation run locally unless you opted in to Private Cloud or your own API key; screenshots go to a cloud model only then. Markdown links remain normal links; externally hosted Markdown images can still be loaded by the renderer.

## iPhone and staying reachable

Rick on the iPhone is a full agent that syncs with the Mac through iCloud and a direct link. The Mac can stay awake and reachable for it, and **Always on** turns the Mac into an always-on agent host. See [iPhone and staying reachable](iphone.md).

## Voice

Hold-to-talk dictation on this Mac and spoken replies. See [Voice](voice.md).

## Memory

See [Memory](memory.md).

## Skills and MCP

See [Skills and MCP](skills-and-mcp.md).
