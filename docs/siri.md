# Rick and Siri

Rick cannot replace system Siri. macOS gives a third-party app three doors, and Rick uses all of them:

```
  Siri / Shortcuts / Spotlight / Action button
        |
        |  App Intents (App/Intents)        rick://  links
        v                                         |
  +--------------------------------------------+  |
  |  Rick.app, already running or cold-started |<-+
  |  RickRuntime waits up to 30 s for startup  |
  +--------------------------------------------+
        |
        +--> Engine (same path as `rick run`)    Ask, Task
        +--> AppDelegate.stopEverything()        Stop
        +--> Time Travel store, on this Mac      Search
        +--> Notch panel                         Open
```

## Intents

| Intent | Does | Phrases (Siri says the app name where it shows `Rick`) |
| --- | --- | --- |
| Ask Rick (`text`, `showInNotch`) | Runs one turn through the engine and returns the answer as text and dialog. With `showInNotch`, types it into the chat and opens the notch instead. | "Ask Rick", "Ask Rick a question" |
| Give Rick a Task (`goal`, `target`) | Starts a background task like the chat's `task start` and returns its ID. `target` is Automatic, This Mac or Sandbox. Sandbox runs the task in the Rick sandbox, and says so when the sandbox is off in Settings. | "Give Rick a task", "Tell Rick to do something", "Start a task in Rick" |
| Stop Everything in Rick | Same as Command-Escape. | "Stop everything in Rick", "Rick stop everything", "Stop Rick" |
| Search Time Travel (`query`) | Top 5 matches from the local screen history. Refuses when Time Travel is off. | "Search Rick Time Travel", "Search my screen history in Rick" |
| Open Rick / Open Time Travel | Opens the notch on the chat or the Time Travel tab. | "Open Rick", "Open Rick Time Travel" |

Apple allows only app names and app enums inside a phrase, so Siri asks for the free text ("What do you want to ask Rick?") after it hears the phrase. In the Shortcuts app the text is a normal field, so a shortcut can pass it in.

## How a headless turn runs

```
  AskRickIntent --> Engine.perform(.run, surface "intent", unattended)
                         |
                         +--> subscribe(task) --> text events --> returned answer
                         |
                         +--> 90 s limit: the task is stopped, the intent says so
```

It is the command line's path, so the same model route, tools, limits and History apply. Nobody watches an intent, so an approval Rick has not already been given is denied instead of waiting. Anything bigger belongs in Give Rick a Task, where approvals show in the notch.

## Limits

- Siri's own wake word, voice and "Siri" brand cannot be replaced. Rick is reached by the phrases above, by Shortcuts, and by Spotlight.
- Phrases are matched by the system. They work once Rick has run at least once and the person has allowed the shortcuts.
- Ask, Give Rick a Task and Stop need the Mac unlocked. Search Time Travel also asks for device authentication.

## Spotlight

Off by default, because chat titles and memories can be private. Settings, General, "Show chats and memories in Spotlight".

```
  chats  (newest 200, title + short preview)  --\
  memories (saved facts)                       ---+--> CSSearchableIndex "com.rick.app", on this Mac only
                                                       an item that looks like a key or password is skipped
```

- Added: after each turn, on rename, and when a memory is saved or undone. Removed: when a chat is deleted or a memory is forgotten, when the setting is turned off, and by Erase All Data. The index is rebuilt at launch and items expire after a month if never refreshed.
- A result opens a `rick://` link: `rick://open`, `rick://chat/ID`, `rick://memory`, `rick://time-travel`. A link only shows something. It never sends a message or starts a task, because any web page can open one.

## Memory suggestions

```
  turn ends (typed or spoken, never a background task or routine)
     |
     +-- only the person's own words
     +-- Apple's on-device model, or patterns when it is not ready
     +-- drop: secrets (SecretGuard), repeats, facts the words do not support
     v
  "Remember: The user's cat is called Pixel?"   [Yes] [No]
     Yes --> MemoryStore.remember (journaled, undoable in Memory)
     No  --> dropped; not offered again until Rick restarts
```

Off with Settings, General, "Suggest things to remember". Nothing here is sent to a cloud route.

## Privacy

- Search Time Travel runs on this Mac. Its matches go only to the shortcut that asked, and the person's shortcut decides what happens next.
- Ask Rick uses the route chosen in Settings, like any other turn, so a cloud route sends the question to that provider after the usual consent.
- The Spotlight index is in the system's search store, readable by anyone who can use search on this Mac while it is on.
