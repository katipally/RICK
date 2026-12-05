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
        +--> Notch panel                         Open
```

## Intents

| Intent | Does | Phrases (Siri says the app name where it shows `Rick`) |
| --- | --- | --- |
| Ask Rick (`text`, `showInNotch`) | Runs one turn through the engine and returns the answer as text and dialog. With `showInNotch`, types it into the chat and opens the notch instead. | "Ask Rick", "Ask Rick a question" |
| Give Rick a Task (`goal`) | Starts a background task like the chat's `task start` and returns its ID. | "Give Rick a task", "Tell Rick to do something", "Start a task in Rick" |
| Stop Everything in Rick | Same as Command-Escape. | "Stop everything in Rick", "Rick stop everything", "Stop Rick" |
| Open Rick | Opens the notch on the chat. | "Open Rick" |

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

- Siri's own wake word, voice and "Siri" brand cannot be replaced. Rick is reached by the phrases above, by Shortcuts and by Spotlight. Rick has no wake word of its own; the microphone opens only while you hold the talk key or use the mic button (README, Voice).
- Phrases are matched by the system. They work once Rick has run at least once and the person has allowed the shortcuts.
- Ask, Give Rick a Task and Stop need the Mac unlocked.

## Memory suggestions

```
  turn ends (typed or spoken, never a background task or watch)
     |
     +-- only the person's own words
     +-- the model for background work and memory, then Apple's on-device model
     +-- drop: secrets (SecretGuard), repeats, facts the words do not support
     v
  "Remember: The user's cat is called Pixel?"   [Yes] [No]
     Yes --> MemoryStore.remember as confirmed (journaled, undoable in Memory)
     No  --> dropped; not offered again until Rick restarts
```

Off with Activity, Memory, Learning, "Suggest things to remember". When that model is a cloud model, these words go to its provider (see What leaves your Mac).

## Privacy

- Ask Rick uses the route chosen in Settings, like any other turn, so a cloud route sends the question to that provider after the usual consent.
