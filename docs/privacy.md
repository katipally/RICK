# What leaves your Mac

Rick runs on your Mac. It has no account, no server of its own that reads your data, no analytics and no advertising. You bring your own key for the AI model you choose, and Rick talks to that model directly from your Mac.

This page lists every kind of data that can leave your Mac, where it goes, when, and how to stop it. Everything not listed here stays on your Mac, in the `.rick` folder in your home folder. Settings > Privacy > Data and storage shows what is kept and has a button that deletes all of it.

## Your messages and Rick's replies

- **What:** what you type or say to Rick, the conversation so far, files and pictures you attach, and the results of the tools Rick uses for you, such as a web page it read or a file it searched.
- **Where:** the model provider you chose in Settings > Brain, for example Anthropic, Google, OpenAI, MiniMax or OpenRouter, using your own key. With a custom server, it goes to the address you entered. With Apple's on-device model, it stays on your Mac. With Apple Private Cloud Compute, it goes to Apple under Apple's Private Cloud Compute terms.
- **When:** every time Rick answers you, runs a task or a routine, and when it reviews finished work to improve a skill. The background helpers below use the same model.
- **How to stop it:** choose Apple's on-device model, or a model server on your own Mac. Each provider's own privacy policy covers what it does with what it receives.

## What you are looking at

- **What:** the name of the app in front, its window title, text you have selected (up to a short excerpt), the text of alerts and dialogs open on screen from any app and, in a browser, the page address without the part after a question mark. When a message seems to be about your screen and the model can read images, a picture of the front window is attached too. Your clipboard is never included.
- **Where:** the same model provider as your messages.
- **When:** with a message you type or say in the notch that may be about what is on screen.
- **How to stop it:** turn off Settings > Privacy > Tell Rick what I am looking at. Apps you mark as sensitive, and password managers, banks and similar apps Rick already treats as sensitive, share only their name and are never captured.

## Screenshots while Rick uses apps

- **What:** pictures of the windows of apps Rick is working in, and what macOS accessibility reports about them, such as button names and text in fields.
- **Where:** the same model provider as your messages.
- **When:** only while Rick is operating an app for you, after you asked it to.
- **How to stop it:** turn off Settings > Privacy > Let Rick control apps, or do not grant Screen Recording and Accessibility. Sensitive apps are never captured.

## Your voice and meetings

- **What:** sound from your microphone, and in a meeting you agreed to record, the sound your Mac plays from the call app.
- **Where:** the sound itself goes nowhere. Speech is turned into text on your Mac. Only the text becomes a message, and that text then goes to your model provider like anything you type. Meeting audio and transcripts are kept on your Mac. When a recording ends, the model you chose reads the whole transcript to write the summary, action items and facts to offer for memory: with a cloud provider the transcript goes to that provider, with Apple's on-device model it stays on your Mac, and with no model selected there is no summary.
- **When:** while you hold the talk key, after you click the mic, while Hey Rick listens for its name (macOS shows the orange microphone indicator the whole time), and during a meeting recording you said yes to.
- **How to stop it:** turn off Push to talk and Hey Rick in Settings > Voice, and do not turn on meeting recording.

## Memory

- **What:** facts and preferences Rick remembers about you, rules it keeps from your corrections (lessons), and skills and routes it saves after tasks.
- **Where:** stored on your Mac, in `.rick/memory` and `.rick/skills`. The parts that fit are added to each message Rick sends to your model provider, so it can use them. Suggest things to remember gives the model you chose, a cloud provider included, your own recent chat messages and the saved memories that match them (see Background helpers).
- **When:** with every message and task.
- **How to stop it:** turn off Suggest things to remember and Learn automatically in Routines > Memory > Learning, and remove memories in Routines > Memory.

### What Rick learns on its own

- **From what:** only your own words and Rick's own replies and outcomes. That is what you type or say in chat, the reply Rick gave just before it (its text, how it ended and the names of the tools it ran), and how a task ended. Never from a web page, mail, file, screen or tool result. A reply that read any of those is withheld from the learning pass, and so is every later reply in that chat.
- **What it keeps:** lasting facts you state about yourself, corrections to those facts, rules from times you corrected Rick, and after a task that failed or was stopped, at most one short rule built from what Rick itself recorded: your request, the tool names and whether each worked, and your correction.
- **Where it is stored:** on this Mac, as plain files in `.rick/memory` (lessons in `.rick/memory/lessons`) and learned skills in `.rick/skills`.
- **What leaves your Mac:** the selected model provider receives the text of each learning pass: your recent messages, Rick's replies before them unless withheld, and up to 40 saved memories and 10 lessons that match them. With Apple's on-device model, it stays on your Mac.
- **What it never changes:** anything you wrote or edited yourself, by hand or in Settings. Rick only offers a change and waits for Yes. Health, money, legal, home location and other people's private details always ask first.
- **How to see it:** Routines > Memory > What Rick learned lists today's learning by pass, every lesson with how often it was used, and learned skills and routes, each with where it came from and when.
- **How to undo it:** Undo this pass reverts a whole learning pass. Each item has its own Undo or Forget.
- **How to export it:** Export all as Markdown in Routines > Memory saves every fact, lesson and archived fact as one file.
- **How to erase it:** Forget all memories in Routines > Memory deletes every fact, your profile lines, lessons, the archive and the undo history, after you confirm. It cannot be undone. Settings > Privacy > Data and storage deletes everything Rick keeps.

## Background helpers

- **What:** your own words after a reply and the reply Rick gave before them, unless that reply read outside content, with the saved memories and lessons that match them, to spot facts worth remembering, corrections, or things you said you will do; a short record of a task that went wrong (request, tool names and status, never tool results), to keep one rule; a meeting transcript, to write its summary and action items; recent activity, to decide whether a suggestion is worth showing; and, if you turn it on, your newest sent messages and mail subjects, to learn your writing style.
- **Where:** the model you chose in Settings > Brain. With Apple's on-device model, it stays on your Mac. With a cloud provider, it goes to that provider. With no model selected, these helpers do not run.
- **When:** after a reply, when a long chat is folded, after a task that failed or was stopped, after a meeting recording ends, while proactive suggestions are on, and at most once a day for writing style. With a billed model, they stop while you are offline and once the day's background budget is spent. That budget is the Routines and background work limit in Settings > Usage, and what they use also counts toward the daily limit.
- **How to stop it:** turn off Suggest things to remember and Learn automatically in Routines > Memory > Learning, the Proactive settings, meeting recording, and Learn my writing style in Sources, or choose Apple's on-device model.

## Personal sources

- **What:** your browser history, Messages, Mail and the places you stay at, each only after you turn it on, plus your calendar, reminders, contacts and photos once you allow access.
- **Where:** indexed only on your Mac. When you ask a question they help answer, the matching items are sent to your model provider with that message. Each source has a cloud setting: Ask each time (the default) asks before a read that would leave your Mac and names where it goes, Allowed reads without asking, and Never keeps it out.
- **When:** only when Rick reads a source to answer you, or for a background helper above.
- **How to stop it:** set the source's cloud setting to Never, or turn the source off in Settings > Privacy > Sources.

## Telegram

- **What:** messages you send Rick from Telegram and Rick's replies, including approval buttons and files you send.
- **Where:** through Telegram's servers (`api.telegram.org`) to your bot, using the bot token you entered. Telegram's own privacy policy applies. The messages then go to your model provider like any other message.
- **When:** only after you connect a bot in Connections > Telegram. With Keep this Mac awake for Telegram on, a small helper keeps checking for messages even when Rick is not open.
- **How to stop it:** turn Telegram off in Connections > Telegram.

## Tool servers (MCP) and skills

- **What:** the requests Rick makes to a tool server you added, and the data those requests carry, such as a search or a file.
- **Where:** the server you added. A server on your Mac stays local. A server on the internet receives the requests, and if it asks you to sign in, its sign-in page opens in your browser.
- **When:** when Rick uses that server's tools for you.
- **How to stop it:** remove the server in Connections > MCP.

## Web pages and search

- **What:** web addresses Rick opens for you and search words.
- **Where:** the website itself, loaded from your Mac. Searches go to your model provider's own search, or to Tavily when you added a Tavily key. With an OpenRouter model, OpenRouter runs the search through Exa, so Exa also receives the search words.
- **When:** when Rick reads the web for you. Rick asks before opening a site it has not been allowed to open.
- **How to stop it:** ask Rick not to browse, or remove the Tavily key.

## Pictures Rick makes

- **What:** the description of a picture you ask Rick to make.
- **Where:** the provider chosen in Settings > Brain > Advanced > Images (OpenAI, Google or OpenRouter), with your key for it, which can be a different provider from the model you chat with. With Apple's image generator, it stays on your Mac.
- **When:** only when you ask Rick for a picture while Images is not Off.
- **How to stop it:** set Images to Off.

## Downloads Rick makes

- **Speech models:** the first time you talk to Rick in a language, macOS downloads its speech model from Apple.
- **Rick's voice:** with Push to talk on, Rick downloads its voice, about 175 MB, once from Hugging Face (`huggingface.co`). Hugging Face sees your internet address, as with any download.
- **Browser:** when Rick needs its own browser, it downloads Google's Chrome for Testing from Google's servers.
- **How to stop it:** turn off Push to talk to skip the voice download. The others happen only when you use the feature that needs them.

## Update checks

- **What:** a request for the list of Rick versions, which carries Rick's version number and your internet address. Rick does not send a system profile.
- **Where:** the update feed that Rick's publisher hosts.
- **When:** about once a day if you allow automatic checks, and when you choose Check for Updates.
- **How to stop it:** turn off Settings > General > Check for updates automatically.

## Crash reports

- **What:** crash and hang reports from macOS.
- **Where:** they stay on your Mac. Rick sends nothing by itself.
- **When:** only if you choose Settings > Privacy > Advanced > Send diagnostics. You see the exact text first, with keys, tokens, email addresses, your account name and the folders and file names of your own files taken out, and then copy it, save it or email it yourself. The latest crash report in Settings > Privacy > Advanced > Diagnostics opens the same way.

## Your keys

API keys and the Telegram bot token are stored in your Mac's Keychain. They go only to the service they belong to, with each request to it.

## Changes to this page

This page describes the version of Rick it ships with. When a new version changes what leaves your Mac, this page changes with it.
