# What leaves your Mac

Rick runs on your Mac. It has no account, no server of its own that reads your data, no analytics and no advertising. You bring your own key for the AI model you choose, and Rick talks to that model directly from your Mac.

This page lists every kind of data that can leave your Mac, where it goes, when, and how to stop it. Everything not listed here stays on your Mac, in the `.rick` folder in your home folder. Settings > Privacy > Data and storage shows what is kept and has a button that deletes all of it. Backups Rick makes of your data stay in `.rick/backups` on your Mac; API keys are never copied into them.

## Your messages and Rick's replies

- **What:** what you type or say to Rick, the conversation so far, files and pictures you attach, and the results of the tools Rick uses for you, such as a web page it read or a file it searched.
- **Where:** the model provider you chose in Settings > Brain, for example Anthropic, Google, OpenAI, MiniMax or OpenRouter, using your own key. With a custom server, it goes to the address you entered. With Apple's on-device model, it stays on your Mac. With Apple Private Cloud Compute, it goes to Apple under Apple's Private Cloud Compute terms.
- **When:** every time Rick answers you, runs a task or a watch, and when it reviews finished work to improve a skill. The background helpers below use the same model, except memory learning, which uses the model set in Settings > Brain > Model for background work and memory.
- **How to stop it:** choose Apple's on-device model, or a model server on your own Mac. Each provider's own privacy policy covers what it does with what it receives.

## What you are looking at

- **What:** the name of the app in front, its window title, text you have selected (up to a short excerpt), the text of alerts and dialogs open on screen from any app and, in a browser, the page address without the part after a question mark. When a message seems to be about your screen and the model can read images, a picture of the front window is attached too. Your clipboard is never included.
- **Where:** the same model provider as your messages.
- **When:** with a message you type or say in the notch that may be about what is on screen.
- **How to stop it:** turn off Settings > Privacy > Tell Rick what I am looking at.

## Screenshots while Rick uses apps

- **What:** pictures of the windows of apps Rick is working in, and what macOS accessibility reports about them, such as button names and text in fields.
- **Where:** the same model provider as your messages.
- **When:** only while Rick is operating an app for you, after you asked it to.
- **How to stop it:** turn off Connections > Apps > Let Rick control apps, or do not grant Screen Recording and Accessibility.

## Your voice

- **What:** sound from your microphone.
- **Where:** the sound itself goes nowhere. Speech is turned into text on your Mac. Only the text becomes a message, and that text then goes to your model provider like anything you type.
- **When:** only while you hold the talk key, after you click the mic until the message is sent, during dictation, or in a voice conversation. The microphone stops, and macOS's orange indicator goes out, the moment that ends.
- **How to stop it:** turn off Push to talk in Settings > Voice, and do not use the mic button.

## Memory

- **What:** facts and preferences Rick remembers about you, rules it keeps from your corrections (lessons), and skills and routes it saves after tasks.
- **Where:** stored on your Mac, in `.rick/memory` and `.rick/skills`. The parts that fit are added to each message Rick sends to your model provider, so it can use them. Suggest things to remember gives the model you chose, a cloud provider included, your own recent chat messages and the saved memories that match them (see Background helpers).
- **When:** with every message and task.
- **How to stop it:** turn off Suggest things to remember and Learn automatically in Activity > Memory > Learning, and forget memories in Activity > Memory.

### What Rick learns on its own

- **From what:** only your own words and Rick's own replies and outcomes. That is what you type or say in chat, the reply Rick gave just before it (its text, how it ended and the names of the tools it ran), and how a task ended. Never from a web page, mail, file, screen or tool result. A reply that read any of those is withheld from the learning pass, and so is every later reply in that chat.
- **What it keeps:** lasting facts you state about yourself, corrections to those facts, rules from times you corrected Rick, and after a task that failed or was stopped, at most one short rule built from what Rick itself recorded: your request, the tool names and whether each worked, and your correction.
- **Where it is stored:** on this Mac, as plain files in `.rick/memory` (lessons in `.rick/memory/lessons`) and learned skills in `.rick/skills`.
- **What leaves your Mac:** the model set in Settings > Brain > Model for background work and memory (the chat model unless you change it) receives the text of each learning pass: your recent messages, Rick's replies before them unless withheld, and up to 40 saved memories and 10 lessons that match them. With On this Mac (Apple's on-device model), it stays on your Mac. If a cloud model fails, Rick tries Apple's on-device model before it pauses learning.
- **What it never changes:** anything you wrote or edited yourself, by hand or in Settings. Rick only offers a change and waits for Yes. Health, money, legal, home location and other people's private details always ask first.
- **How to see it:** Activity > Memory shows every fact with the message it came from, its status (tentative, learned or confirmed) and its source (You wrote, Learned or Outside content); Recent changes lists each change by learning pass; lessons show how often they were used, and learned skills and routes show where they came from and when.
- **How to undo it:** Undo this pass reverts a whole learning pass. Each change has its own Undo, and each fact its Forget.
- **How to export it:** Export all as Markdown in Activity > Memory saves every fact, lesson and fact you let go as one file.
- **How to erase it:** Forget all memories in Activity > Memory forgets every fact on all your devices, your About you lines, lessons, what was let go and the undo history, after you confirm. It cannot be undone. A forgotten fact leaves an empty marker naming the device and reason, so the forget reaches your other devices; markers are removed after 90 days. Settings > Privacy > Data and storage deletes everything Rick keeps.

## Background helpers

- **What:** your own words after a reply and the reply Rick gave before them, unless that reply read outside content, with the saved memories and lessons that match them, to spot facts worth remembering, corrections, or things you said you will do; a short record of a task that went wrong (request, tool names and status, never tool results), to keep one rule; recent activity, to decide whether a suggestion is worth showing; and, if you turn it on, your newest sent messages and mail subjects, to learn your writing style.
- **Where:** the model you chose in Settings > Brain, and for memory learning the model set in Model for background work and memory. With Apple's on-device model, it stays on your Mac. With a cloud provider, it goes to that provider. With no model selected, these helpers do not run.
- **When:** after a reply, when a long chat is folded, after a task that failed or was stopped, while proactive suggestions are on, and at most once a day for writing style. With a billed model, they stop while you are offline, once the day's background budget is spent, and at 80 percent of the monthly spending limit. That budget is the Background work limit in Settings > Brain > Usage, and what they use also counts toward the daily limit.
- **How to stop it:** turn off Suggest things to remember and Learn automatically in Activity > Memory > Learning, the Proactive settings, and Learn my writing style in Sources, or choose Apple's on-device model.

## Personal sources

- **What:** your browser history, Messages, Mail and the places you stay at, each only after you turn it on, plus your calendar, reminders, contacts and photos once you allow access.
- **Where:** indexed only on your Mac. When you ask a question they help answer, the matching items are sent to your model provider with that message. Each source has a cloud setting: Ask each time (the default) asks before a read that would leave your Mac and names where it goes, Allowed reads without asking, and Never keeps it out.
- **When:** only when Rick reads a source to answer you, or for a background helper above.
- **How to stop it:** set the source's cloud setting to Never, or turn the source off in Settings > Privacy > Sources.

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

## Your Safari

- **What:** the pages Rick opens in your own Safari, where you are signed in, and what it reads or types there. Password, one-time code and card fields are never read or typed.
- **Where:** the website, loaded by your Safari with your sign-ins. What Rick reads from the page goes to your model provider like any page it reads.
- **When:** only while Connections > Apps > Use my Safari is on, only in tabs Rick opened itself, and only after you allow each page it opens.
- **How to stop it:** turn off Use my Safari (it is off unless you turn it on).

## Pictures Rick makes

- **What:** the description of a picture you ask Rick to make.
- **Where:** the provider chosen in Settings > Brain > Advanced > Images (OpenAI, Google or OpenRouter), with your key for it, which can be a different provider from the model you chat with. With Apple's image generator, it stays on your Mac.
- **When:** only when you ask Rick for a picture while Images is not Off.
- **How to stop it:** set Images to Off.

## Downloads Rick makes

- **Speech models:** the first time you talk to Rick in a language, macOS downloads its speech model from Apple.
- **Rick's voice:** with Push to talk on, Rick downloads its voice, about 175 MB, once from Hugging Face (`huggingface.co`). Hugging Face sees your internet address, as with any download.
- **Browser:** when you choose Chrome for browsing and no Chromium browser is installed, Rick downloads Google's Chrome for Testing from Google's servers. Rick's own browser is built into macOS and downloads nothing.
- **How to stop it:** turn off Push to talk to skip the voice download. The others happen only when you use the feature that needs them.

## Update checks

- **What:** a request for the list of Rick versions, which carries Rick's version number and your internet address. Rick does not send a system profile.
- **Where:** the update feed that Rick's publisher hosts.
- **When:** about once a day if you allow automatic checks, and when you choose Check for Updates.
- **How to stop it:** turn off Settings > General > Check for updates automatically.

## Crash reports

- **What:** crash and hang reports from macOS. A report holds Rick's version, your Mac's model and macOS version, up to the three newest crash and hang reports (which can include app and process names and error text) and the last lines of Rick's log. It never holds your messages, transcripts or selected text.
- **Where:** they stay on your Mac. Rick sends nothing by itself. The report is copied to your clipboard, and you choose whether to paste it into a GitHub issue. Issues on this project are public, so anyone can read what you post.
- **When:** only if you choose Settings > Privacy > Advanced > Send diagnostics. You see the exact text first, with keys, tokens, email addresses, your account name, the folders and file names of your own files, and the credentials, query and fragment of web addresses taken out. Taking these out is pattern-based and can miss things, so read the text before you share it. Then you can copy it, save it, or choose **Copy and open issue**, which copies it and opens a new issue page on GitHub without posting anything. The latest crash report in Settings > Privacy > Advanced > Diagnostics opens the same way.

## Your keys

API keys are stored in your Mac's Keychain. They go only to the service they belong to, with each request to it.

## Changes to this page

This page describes the version of Rick it ships with. When a new version changes what leaves your Mac, this page changes with it.
