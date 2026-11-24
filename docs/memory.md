# Memory

Rick remembers what you tell it, saves some lasting facts on its own, and keeps rules from your corrections. Every memory is a plain file in `~/.rick/memory` that you can read, edit or delete.

```
 you say it ----------> memory tool (save) ---------------------+
 your own words in chat -> reflect pass: selected model proposes |
        low stakes: saved (origin chat), announced with Undo     +--> ~/.rick/memory/<id>.md
        sensitive: offered, waits for Yes -----------------------+
 a correction --------> reflect pass, one quoted rule -----------+--> ~/.rick/memory/lessons/<id>.md
 daily lint (no model) -> archive expired, stale, duplicate ------> ~/.rick/memory/archive/
                                                                 |
 every change -----> ~/.rick/memory/.journal (newest 200) -------+ Undo puts the old file back
```

## Files

```
~/.rick/memory/
  <id>.md          one fact per file: front matter, then the fact
  profile.md       identity lines, "- Label: value", read first into every chat
  lessons/         rules kept from corrections, same format, its own journal
  archive/         facts that stopped holding or were replaced, with the reason
  .journal/        undo copies, newest 200 entries
  .vectors         cached embeddings; rebuilt when missing or stale
  .reflected       how far the reflect pass has read (see below)
```

- A fact is at most 300 characters, its source quote at most 240, the profile at most 1,200, a lesson at most 600.
- A file that cannot be read is skipped and left alone. A fact you write by hand, with no front matter, is a plain fact.
- Keys, tokens, passwords and card numbers are refused (`SecretGuard`) and never saved.

### Fact fields

Front matter always has `created` and `source` (your words). The rest are optional, and an old file without them loads with the defaults.

| Field | Values | Default |
|---|---|---|
| `kind` | `fact`, `preference`, `plan`, `event`, `possession` | `fact` |
| `status` | `stated` (you said it), `observed` (seen in what you did), `tentative` (inferred) | `stated` |
| `on` | `YYYY-MM-DD`, when a plan or event happens | none |
| `until` | `YYYY-MM-DD`, the last day the fact holds | none |
| `seen` | when you last said or confirmed it | the `created` date |
| `confirmations` | how many times it was said | 1 |
| `supersedes` | the id of the fact this one replaced | none |
| `origin` | `chat`, or `agent:<id>`; empty for a hand-written file | empty |

- Saving the same thing again (same words in order, ignoring case, punctuation and filler) keeps the file and adds a confirmation instead of a second copy. The higher status wins.
- A fact past its `until` date leaves search and prompts at once, even before the daily lint archives it.

## Where facts come from

| Source | How | Asks first |
|---|---|---|
| You ask | the `memory` tool's `save` action, with a sentence Rick writes | Yes, unless your message asked Rick to remember |
| Your own words | the background reflect pass: the selected model proposes facts from your recent messages | Low-stakes facts are saved with origin `chat` when **Learn automatically** is on, and announced with Undo. Sensitive ones wait for Yes |
| A correction | the same pass proposes one rule | Saved to `lessons/` and announced with Undo. Needs **Learn automatically** on |
| A meeting | offers from the meeting write-up | Each one needs Save |

- **Sensitive.** Health, money, legal, religion, politics, sexual orientation, addresses, phone numbers, email, birthdays and details about other people always ask, even with **Learn automatically** on.
- **Learn automatically** and **Suggest things to remember** are in Settings → General. Both are on by default. The pass runs when either is on.
- The selected model is the one chosen under Settings → Brain. It is the only model used and nothing falls back to another. If it is a cloud provider, your messages go to it like any cloud request, and facts about health, money, law, belief or where you live are left out of what it is shown.

## The `memory` tool

| Action | Argument | Result |
|---|---|---|
| `save` | a short sentence, plus optional `kind`, `until` (`YYYY-MM-DD`) and `replaces` (a fact id from search) | Saves a fact. With `replaces`, the old fact is archived as superseded. Asks as in the table above |
| `search` | words, or a fact id | Up to five matches with their ids. Never asks |
| `delete` | your words for what to forget | Removes the best match after an approval that names it |
| `profile` | `Label: value`, such as `Name: Sam` or `Preferences: ...` | Sets that line in `profile.md`. An empty value removes it. Asks as `save` does |

- **Forget.** `delete` takes the top match for your words, with no search first, and asks with that fact's text. Once forgotten, the fact stays in the current chat's prompt and leaves new chats.
- **Journal.** Every save, update, archive and forget is written to `.journal` before the file changes. A forget shows an **Undo** line in Settings → Memory, and the change is also kept in Rick's undo journal, for as long as undo copies are kept (30 days by default).

## The reflect pass

```
 turn ends ---2 min quiet---> reflect          also once at launch
                               |
   skipped in Low Power Mode or serious heat, or with no model selected
                               |
   runs when >= 8 of your messages are waiting, or an hour passed since the last pass
                               |
   up to 3 windows of 40 messages, oldest first, since the mark in .reflected
                               v
   selected model: add / archive / lesson ops, each citing one message and quoting it
                               v
   MemoryOps.verify: every quote is in that message, word for word  ---> any miss drops the whole batch
                               v
   save low-stakes, offer sensitive, then move the mark
```

- It reads only your own messages. Replies, tool results, pages and the screen are never read. A message with an attachment, or one that looks like a secret, is skipped.
- Each op must quote 8 to 240 characters that appear in the cited message. One failed quote, an unknown fact id or text the store would refuse throws out the whole batch, so a model cannot save what you did not say. A fact must also share at least 60% of its content words with that message.
- At most 6 ops a window. The model is shown up to 40 saved facts that match the messages, so it can archive one that is no longer true (superseded or contradicted) or mark a new fact as replacing one.
- **Sensitive** facts are offered with Yes and No when **Suggest things to remember** is on. A No is remembered in `~/.rick/proactive/declined-facts.json`, so the same fact is not offered again.
- **Lessons** come from a message where you corrected Rick or said how it should act. The rule must quote your words, must not be about a sensitive subject, and must not repeat a lesson Rick already has.
- **Watermark.** `~/.rick/memory/.reflected` holds the newest message handled. Messages older than 30 days are skipped. A window that fails three times in a row is skipped so it cannot block the rest.
- One notice per hour covers what was learned (`Learned: ...`, `Updated N memories` or `No longer true: ...`). Its **Review** opens Memory. Its **Undo** reverts that hour's items and keeps those facts from being offered again. Notices go through the nudge engine, so they follow volume and quiet hours (see [Proactive](proactive.md)).

## Maintenance

Once a day (and at launch) `MemoryStore.lint` moves facts to `~/.rick/memory/archive/`. No model reads anything.

| Archived as | When |
|---|---|
| expired | its `until` date has passed |
| stale | a plan whose date (or last seen day) is over 60 days ago, or a tentative fact from chat last seen over 60 days ago, with at most one confirmation |
| duplicate | the same wording, kind and origin as a better copy. The kept copy takes on the confirmations |

- A hand-written fact (no origin) is never touched. A `stated` fact is archived only when its own `until` has passed.
- Archiving is journaled, so Undo works, and each archived fact shows its reason and date under **Archived** in the Memory pane, with **Restore**. A restored fact comes back as a plain fact.

## Agent memory

A named agent's facts carry the origin `agent:<id>`. It reads the shared memory plus its own namespace, and saves, updates and forgets only in its own. A chat or another agent never sees them, by search, recall or fact id. Deleting an agent leaves its facts on disk.

## Learned today and Lessons

Routines > **Memory** shows:

- **Learned today (N).** Facts saved on your own since midnight. **Undo** puts the file back as it was. **Forget** removes the fact.
- **Lessons (N).** Rules kept from corrections. **Edit** rewrites the text in place and **Forget** removes it.
- The memory settings.

## What a chat reads

```
 every turn ---> standing note, in the cached system prompt
                 profile lines, then your stated preferences, in id order
                 recomputed each turn; its bytes change only when one of them does

 each message --> recall block, in the turn's context
                  facts that match the words, then facts saved in the last 4 hours, up to 10
                  lessons that match the words, up to 3
                  facts the note or earlier messages already list are left out
```

- The standing note and the recall block each get half of 1/40 of the context window, at most 2,000 characters, so a long chat cannot grow the prompt without limit.
- The recall block is headed "Memory relevant to this message:" and, when lessons match, "Lessons from the user's past corrections, follow them:".
- Dates show with the fact, as `(on 2026-12-01 until 2026-12-03)`, and a lesson ends with the day it was saved. A spoken turn reads no recall, so it reaches the model sooner.
- Facts a task recalled are noted, so the reply's **Used memory** note, shown with Show Details on, can name them.

## Code

- `Packages/RickKit/Sources/RHome/MemoryStore.swift`: facts, fields, journal, archive, search, standing note and per-message recall.
- `Packages/RickKit/Sources/RHome/MemoryOps.swift`: what a model may propose and the quote check.
- `Packages/RickKit/Sources/RHome/MemoryLint.swift`: the daily maintenance rules.
- `Packages/RickKit/Sources/RHome/Lessons.swift`: lesson vetting.
- `Packages/RickKit/Sources/RHome/MemorySuggestions.swift`: grounding and the sensitive list.
- `Packages/RickKit/Sources/RTools/MemoryTools.swift`: the `memory` and `memory_edit` tools.
- `App/Chat/MemorySuggester.swift`: the reflect pass, automatic saves, lessons, the notice and the daily lint.
- `App/Core/TurnKit.swift` (`memoryNote`, `memoryRecall`): the standing note and the recall block.
- `App/Views/MemoryConnectionsSettings.swift`: the Memory pane, Archived and Restore.
- `App/Views/Routines/LearnedMemory.swift`: Learned today and Lessons.
