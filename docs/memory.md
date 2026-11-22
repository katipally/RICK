# Memory

Rick remembers what you tell it, saves some lasting facts on its own, and keeps rules from your corrections. Every memory is a plain file in `~/.rick/memory` that you can read, edit or delete.

```
 you say it ----------> memory save ----------------------------+
 your own words in chat -> Apple's model lists lasting facts    |
        low stakes: saved (origin chat), announced with Undo    +--> ~/.rick/memory/<id>.md
        sensitive: offered, waits for Yes ----------------------+
 a correction --------> Side jobs model, once, one rule ----------+--> ~/.rick/memory/lessons/<id>.md
                                                                |
 every change -----> ~/.rick/memory/.journal (newest 200) ------+ Undo puts the old file back
```

## Files

```
~/.rick/memory/
  <id>.md          one fact per file: front matter (created, source, origin), then the fact
  profile.md       identity lines, "- Label: value", read first into every chat
  lessons/         rules kept from corrections, same format, its own journal
  .journal/        undo copies, newest 200 entries
  .vectors         cached embeddings; rebuilt when missing or stale
```

- A fact is at most 300 characters, its source quote at most 240, the profile at most 1,200, a lesson at most 600.
- A file that cannot be read is skipped and left alone. A fact you write by hand, with no front matter, is a plain fact.
- Keys, tokens, passwords and card numbers are refused (`SecretGuard`) and never saved.

## Where facts come from

| Source | How | Asks first |
|---|---|---|
| You ask | the `memory` tool's `save` action, with a sentence Rick writes | Yes, unless your message asked Rick to remember |
| Your own words | after a reply, Apple's on-device model (or patterns, when it is not ready) lists lasting facts you stated about yourself | Low-stakes facts are saved with origin `chat` when **Learn automatically** is on, and announced with Undo. Sensitive ones wait for Yes |
| A correction | the Side jobs model you chose reads a message that corrects Rick, once, and returns one rule | Saved to `lessons/` and announced with Undo. Nothing is read when Side jobs is "Same as chat". Lessons also need **Learn automatically** on |
| A meeting | offers from the meeting write-up | Each one needs Save |

- **Grounding.** A fact or lesson must share at least 60% of its content words with your message. A model cannot save what you did not say.
- **Sensitive.** Health, money, legal, religion, politics, sexual orientation, addresses, phone numbers, email, birthdays and details about other people always ask, even with **Learn automatically** on.
- **Learn automatically** and **Suggest things to remember** are in Settings → General. Both are on by default, and both read only your own words.
- The Side jobs model is the one chosen under Settings → Brain. If that is a cloud provider, the correction goes to it like any cloud request.

## The `memory` tool

| Action | Argument | Result |
|---|---|---|
| `save` | a short sentence | Saves a fact. Asks as in the table above |
| `search` | words, or a fact id | Up to five matches with their ids. Never asks |
| `delete` | your words for what to forget | Removes the best match after an approval that names it |
| `profile` | `Label: value`, such as `Name: Sam` or `Preferences: ...` | Sets that line in `profile.md`. An empty value removes it. Asks as `save` does |

- **Forget.** `delete` takes the top match for your words, with no search first, and asks with that fact's text. Once forgotten, the fact stays in the current chat's prompt and leaves new chats.
- **Journal.** Every save, update and forget is written to `.journal` before the file changes. A forget shows an **Undo** line in Settings → Memory, and the change is also kept in Rick's undo journal, for as long as undo copies are kept (30 days by default).

## What a chat reads

```
 chat starts ---> snapshot, read once and kept for the chat
                  profile lines, then facts that match the first message, then the newest
                  at most 1/40 of the context window, and 4,000 characters

 each message --> recall block, in the turn's context (the cached system prompt is unchanged)
                  lessons that match the words, up to 3
                  facts that match the words, plus facts saved in the last 4 hours, up to 6
                  facts the snapshot already lists are left out
```

- The recall block is headed "Memory relevant to this message:" and, when lessons match, "Lessons from the user's past corrections, follow them:".
- Its room is a quarter of the snapshot's share, so a long chat cannot grow the prompt without limit.
- Facts a task recalled are noted, so the reply's **Used memory** note, shown with Show Details on, can name them.

## Agent memory

A named agent's facts carry the origin `agent:<id>`. It reads the shared memory plus its own namespace, and saves, updates and forgets only in its own. A chat or another agent never sees them, by search, recall or fact id. Deleting an agent leaves its facts on disk.

## Learned today and Lessons

Routines > **Memory** shows:

- **Learned today (N).** Facts saved on your own since midnight. **Undo** puts the file back as it was. **Forget** removes the fact.
- **Lessons (N).** Rules kept from corrections. **Edit** rewrites the text in place and **Forget** removes it.
- The memory settings.

A learned fact is announced with one notice per hour (`Learned: ...` or `Learned N things`), which opens Memory on **Review**. Its **Undo** reverts that hour's items and also keeps those facts from being offered again. Notices go through the nudge engine, so they follow volume and quiet hours (see [Proactive](proactive.md)).

## Lessons from corrections

```
 message ----> Lessons.mayCorrect (cheap cue check: no, wrong, actually, next time, from now on,
               don't/never/stop + word, instead of, you should have, undo that)
        | yes
        v
 Side jobs model: isCorrection? + one rule, as an instruction, using only the user's words
        |
        v
 Lessons.vet: grounded, not sensitive, not already known ---> memory/lessons/
```

Nothing is read when no Side jobs model is chosen, and a lesson is never written from a model's guess alone.

## Code

- `Packages/RickKit/Sources/RHome/MemoryStore.swift`: facts, journal, search, snapshot and per-message recall.
- `Packages/RickKit/Sources/RHome/Lessons.swift`: the correction cue and lesson vetting.
- `Packages/RickKit/Sources/RHome/MemorySuggestions.swift`: the first-person cue, grounding and the sensitive list.
- `Packages/RickKit/Sources/RTools/MemoryTools.swift`: the `memory` tool.
- `App/Chat/MemorySuggester.swift`: the pass after each reply, automatic saves, lessons and the notice.
- `App/Core/TurnKit.swift` (`memoryRecall`): the per-message recall block.
- `App/Views/Routines/LearnedMemory.swift`: Learned today and Lessons.
