# Settings tour

Settings has four labeled tabs along a top bar: **General**, **Brain**, **Voice** and **Privacy**. When the labels do not all fit, only the selected tab keeps its label. The Left and Right arrow keys move between tabs while the bar has focus, and stop at either end. The open tab is remembered until Rick quits.

The Brain tab has its own page: [Brains and models](brains.md).

## General

**General.** Custom instructions; **Answers** with **When Rick answers** (**Pill first** or **Open panel**; `auto_open_on_answer`, off by default), Show details, Notify me about background tasks and **Sound effects** (`sound_effects`, on by default: soft system sounds and trackpad taps when listening starts and ends, a task finishes or Rick needs your approval). **Suggest things to remember** and **Learn automatically** live beside Memory, under Activity > Memory > Learning. **Proactive** has **Let Rick speak up**, **How often** (Low, Normal or High; the switch turns it off), and Quiet hours; its own **Advanced** holds which sources may speak (reminders, promises, follow-ups, side chats, watching, and Mail, Messages and Calendar), Focus and blocked suggestions. **Startup** has **Start Rick at login** and **rick command line tool**, the two setup questions, which show what is true on this Mac and undo it when turned off (see [Command line](command-line.md)); `rick doctor` reports the running copy, the background driver, what is blocked and what Rick found installed. **Updates** (only in a release build with an update feed) has **Check for updates automatically** and **Check…**. A collapsed **Advanced** section holds Search inside files, Open ~/.rick in Finder, Set up Rick, **About** (the license agreement and acknowledgements) and the version line.

## Voice

**Voice.** The **Push to talk** switch (which gates everything below it) with its key, the status of Rick's voice (it installs itself once, when Push to talk is on; Install and Retry buttons appear if it did not), spoken progress and results, **My words** (names and terms the speech engine gets wrong; `voice_dictionary`) and **Speak suggestions** (reads aloud a suggestion Rick shows on its own; `speak_proactive`, on by default). Push to talk is hold only: hold the key, speak, release to send; the composer's mic button is the one click way to talk. There is no listening while Rick speaks.

More on dictation and spoken replies: [Voice](voice.md).

## Privacy

**Privacy.** **What leaves your Mac** at the top, then Approvals, Remembered permissions, **System access**, which lists every permission Rick can use (Microphone, Accessibility, Screen Recording, Automation, Calendar, Reminders and Contacts) with live status, **Allow…** and **Open Settings**, the same list setup shows, so any of them can be rechecked later, browser logins, **Tell Rick what I am looking at** (`front_context`, off until you allow it in setup or here, including when `settings.json` has no such key; see [Screen context and delegation](computer-use.md#screen-context-and-delegation)), **Data and storage**. A collapsed **Advanced** section holds Sentinel and **Diagnostics**. **Personal sources** are set here too, each off until you turn it on; see [Personal sources](features.md#personal-sources). **Data and storage** shows what Rick stores and how much, sets how long the activity log (`audit_retention_days`, 90 by default) and undo copies (`undo_retention_days`, 30 by default) are kept, and has **Back up now** and **Restore** (see [Rick home](rick-home.md)) and **Delete all data**, which asks first, erases backups too, can also remove the API keys saved in the Keychain, and restarts Rick. The log prunes only rows whose hash chain still verifies; if the chain is broken, nothing is pruned and an error is logged.

What each setting sends off the Mac: [What leaves your Mac](privacy.md).
