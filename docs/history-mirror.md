# Chat history files

Rick keeps every chat in two places:

```
  Rick  --writes-->  data/rick.sqlite   source of truth
    |
    '--mirrors-->    history/*.jsonl    readable copy, one file per chat
```

**The files are read-only output. Rick never reads them back. Edits to history files are overwritten, and files you delete come back. The database is the source of truth.** To search, grep, back up or feed your chats to another tool, use the files. To change a chat, use Rick.

## Where and what

`~/.rick/history/<yyyy-MM-dd>_<HHmm>_<slug>__<chat id>.jsonl`

- The date and time are the chat's start in your local time zone.
- The slug is the chat's title (or its first message, until you rename it) as lowercase ASCII kebab-case, at most 40 characters, and `chat` when nothing is left (for example an emoji-only title).
- The chat id is the stable part. Renaming a chat renames its file, and Rick finds the file by the id.
- A chat with no active messages has no file.

Example name: `2027-01-15_1330_trip-to-lisbon__AAAAAAAA-0000-0000-0000-000000000001.jsonl`

## Format

UTF-8, one JSON object per line, keys sorted, no pretty-printing. Timestamps are ISO 8601 with the local time zone offset.

Line 1 is the header:

```json
{"created_at":"2027-01-15T13:30:00+05:30","id":"AAAAAAAA-0000-0000-0000-000000000001","message_count":2,"title":"Trip to Lisbon","type":"chat","updated_at":"2027-01-15T13:30:02+05:30","version":1}
```

`title` is the name History shows. `updated_at` is the chat's last activity. `message_count` is the number of message lines that follow.

Then one line per active message, in order. Messages replaced by a retry are not listed.

```json
{"content":[{"text":"Look at this","type":"text"},{"path":"data/attachments/<sha256>.png","type":"image"}],"created_at":"2027-01-15T13:30:00+05:30","id":"...","role":"user","seq":0,"status":"complete","type":"message"}
```

`role` is `user`, `assistant`, `system` or `tool`. `status` is `streaming`, `complete`, `aborted`, `interrupted`, `truncated` or `error`.

Content blocks:

| Block | Shape |
| --- | --- |
| text | `{"type":"text","text":"..."}` |
| image | `{"type":"image","path":"data/attachments/<sha>.<ext>"}`, a path relative to `~/.rick` |
| image still stored inside the database (old chats) | `{"type":"image","inline":true,"bytes":N}` |
| tool step | `{"type":"tool","name":"...","argument":"...","status":"running\|done\|failed\|denied","result":"...","duration_ms":1250}` (`null` when no duration is known) |
| thinking | `{"type":"thinking","text":"..."}` |
| failure | `{"type":"failure","message":"..."}` |

Image bytes are never written to history files.

## When files change

Every database write that changes a chat updates that chat's file only: a new message, a finished reply, a rename, a delete, a retry, and the one-time move of images out of the database. A reply that is still streaming is written at most once every 2 seconds, and its final state is always written. Writes happen in the background, never block a send, and cost time proportional to the messages in that chat. Rick also flushes pending writes when it quits.

Each write goes to a hidden temp file in the same folder and is renamed over the old file, so a crash leaves either the old file or the new one, never half of one.

## Self-repair

On every launch, in the background, Rick compares the folder with the database:

- A chat with no file, or whose file header differs from the database, is rewritten. This is also how the first launch after upgrading fills the folder with your existing chats.
- A file whose chat no longer exists, or has no active messages, is deleted.
- Two files for one chat (for example after a crash during a rename) collapse to one.
- Files that are not named like the pattern above are never touched. Rick logs their names once per launch in `logs/rick.log`. Hidden files and temp files are ignored.

After the image move, every file is rewritten once, because image blocks change from `inline` to `path`.

This is safe to repeat: a folder that is already right costs one directory listing and one header read per chat, and writes nothing.

There is no setting for any of this.
