# Telegram

Talk to Rick from your phone through a Telegram bot you create. It is the same Rick: the same tools and the same approvals as the notch, only the medium differs.

```
 phone (Telegram) <--long poll--> Rick Keeper <--local socket--> Rick on your Mac
   your message  --------------------------------->  a normal chat turn, tools and approvals as usual
   reply (text, photos) <--------------------------
   Allow / Deny buttons <------------------------->  the same approver as the notch
```

Rick Keeper is a small background helper inside Rick.app. It holds the bot token, polls Telegram, and can keep the Mac awake. Rick does the thinking.

## Setup

1. In Telegram, open @BotFather and send `/newbot`. Follow it and copy the token.
2. In Rick, open Connections > Telegram, paste the token and press **Connect**. Rick checks it with Telegram first.
3. Send the bot any message within 10 minutes. The first private message pins you as the owner, and Rick answers "Paired with Rick on <Mac name>."

- Only that person, in that private chat, can talk to Rick. Everyone else is ignored, and so are group chats.
- **Reset pairing** forgets the owner and opens a new 10 minute window. **Disconnect** turns the channel off.
- Status shows Connected, Waiting for your first message, Pairing timed out (Try again), Offline (retrying), Another program is using this bot, Keeper not running, or Token refused (paste a new one). While waiting to pair, **Cancel** turns the channel off.
- Connecting removes any webhook on the bot, because Rick reads messages by polling.
- **Connect** registers Rick Keeper as a login item. If macOS asks, approve it in System Settings > General > Login Items. Until it runs, Status says "Keeper not running" and Connections shows an **Approve in System Settings** button when that is the reason.
- **Disconnect** removes the token from the keeper and unregisters it.

## What it does

| You do | Rick does |
|---|---|
| Send text | Runs it as a chat turn and answers in the same chat |
| Send a photo or a file | Reads it with your message (the largest photo size, or the document). A file it cannot read says so |
| Send a voice note | See Voice notes below |
| `/status` (or `/tasks`) | Says whether it is working on your last message and lists up to 5 running background tasks |
| `/stop`, or "stop" | Stops everything and answers "Stopped." |
| Tap Allow or Deny | Answers the approval. Or type yes or no |
| Tap Stop on a countdown | Cancels the action |

- **Approvals.** An approval from a phone turn, or from a task while you are away, shows as a message with **Allow** and **Deny**. The phone only ever allows once. A request too long to show whole can only be denied there. If you answer on the Mac first, the phone message is edited to "Answered on your Mac".
- **Cancel window.** Actions started from the phone wait 12 seconds first, with a message "... in 12s" and a **Stop** button. It is then edited to "Cancelled." or "Done."
- **Replies** are plain text. A long reply is cut at a paragraph, line or space into messages under 4,000 characters, at most 6. If it still does not fit, the last one ends with "(full reply on your Mac)". Photos Rick makes are sent as photos.
- **Old messages.** A message more than 15 minutes old when Rick handles it, such as one that waited out a sleep, is not run. Rick quotes it and asks you to reply `go` to run it.
- **Typing.** Rick shows "typing" while a reply runs.

## Staying reachable

Rick Keeper runs whenever Telegram is connected, so messages are collected even while Rick is closed. Under **Stay reachable** in Connections > Telegram:

- **Keep this Mac awake for Telegram** (`stay_reachable`) holds the Mac awake so your phone gets answers while you are out. The hold is visible, never silent: Settings says "Holding since 10:42".
- **Lid closed on battery** (`lid_awake`) keeps answering with the lid shut. It needs an admin helper, a small root service that sets the system's lid-closed sleep. **Install** it, then approve it once in System Settings > General > Login Items (the button changes to **Approve in System Settings**). The toggle stays off until the helper is ready. **Remove** uninstalls it.
- Both settings are locked to Settings: the `settings` tool cannot change them.

The hold pauses by itself, and says why:

| State | Shown |
|---|---|
| On battery at 20% or lower | Paused: battery 19% |
| Low Power Mode on | Paused: Low Power Mode |
| 8 hours since it began | Paused: 8 hour limit |
| Keeper not running | Keeper not running |

Plugged in, battery level does not pause it. A hold paused for battery returns at 25%, so a charge hovering at the line does not flap. Switching **Keep this Mac awake** off and on again starts a new 8 hours. Quitting Rick or an update leaves the keeper running; Disconnect and **Delete all data** stop and clear it.

What the keeper sends to Rick is checked by Rick: only a process signed by the same team as Rick, named `com.rick.keeper`, is accepted on the engine socket. Messages the keeper has delivered are counted by Telegram update number, so an update is never run twice and one that arrives while Rick is quitting is kept for the next launch. Replies wait in a short queue (200 items or 30 minutes) while the keeper is away and go out when it is back; the token is kept until the keeper takes it.

## Locked screen

A locked Mac still answers Telegram, because Rick and the keeper keep running, but it cannot use apps on screen until you unlock it. If a turn needs the screen while the Mac is locked, Rick says so in the chat ("the Mac is locked; unlock it or I'll do it when you're back"), then waits for the unlock (`wait_until` with `screen_unlocked`) and ends its reply. When the Mac unlocks, the task continues and its result comes back to Telegram like any task result from a phone message.

## When you are away

You count as away when the screen is locked, or when nothing was touched for 10 minutes and the notch is closed.

- A task result or question goes to the phone when a phone message started the task, or when you are away. Progress notes do not.
- An approval from a task goes to the phone while you are away.
- A proactive suggestion goes to the phone only while you are away, at most 3 a day.

## Voice notes

At the time of writing, the code handles a voice note sent with no text: Rick downloads it and transcribes it on this Mac with the same on-device speech model as the talk key, then treats the words like a typed message. Your custom dictionary is applied. If nothing is heard, or the language is unsupported, it says so in the chat. Nothing is sent anywhere for the transcript. Rick does not send voice replies; replies are text and photos.

## Privacy

- The bot token is kept by Rick Keeper in the Keychain (service `com.rick.keeper`), never in a file. A token saved by an earlier Rick under `com.rick.telegram` moves to the keeper the first time it connects and is then deleted. `~/.rick/telegram.json` holds the bot name, the owner and chat ids, the polling position, the last 50 conversations a phone message touched, and the daily nudge count.
- Files from your phone are staged in `~/.rick/run/inbox/` and pictures Rick sends in `~/.rick/run/outbox/`; each is deleted once used or sent.
- Telegram bot chats are not end-to-end encrypted. Telegram can read what passes through them, so keep secrets out of this chat.
- Messages from anyone but the paired owner are ignored.
- Wiping Rick's data unregisters the keeper and the admin helper, runs `rick-keeper --erase`, and removes the token and `telegram.json`.

## Code

- `Packages/RickKit/Sources/RTelegram/TelegramChannel.swift`: config, pairing, routing, away rule and reply chunking.
- `Packages/RickKit/Sources/RTelegram/TelegramAPI.swift` and `TelegramPoller.swift`: the Bot API client and the polling loop, which run in the keeper.
- `Packages/RickKit/Sources/RChat/TelegramApprovals.swift`: approvals on the phone.
- `App/Chat/TelegramService.swift`: the service that ties it to chat, tasks and nudges.
- `App/Chat/KeeperHub.swift`: the link to Rick Keeper: sequence numbers, the replay queue, and the keeper's status. `Packages/RickKit/Sources/REngine/EngineServer.swift` admits the keeper and carries its frames (`REngineWire/KeeperWire.swift`).
- `App/Core/KeeperControl.swift` and `App/Core/LidHelperControl.swift`: registering the keeper agent and the admin helper.
- `Packages/RickKit/Sources/RPower`: the awake hold, its battery and time rules, and the helper's interface.
- `App/Views/Connections/TelegramPane.swift`: Connections > Telegram.
- `App/Core/DataEraser.swift`: the wipe.
