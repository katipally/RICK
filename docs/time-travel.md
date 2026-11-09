# Time Travel

Design spec, written 2026-11-05 for macOS 27. Implemented so far: TT1, TT2, and the TT4 power profiles and Delete range.

Time Travel is Rick's memory of what was on your screen and what was said in your meetings. Screen capture runs in the background while the feature is on. Audio is recorded only inside a meeting you said yes to. You scrub a timeline, search by words or meaning, and Rick can search it for you through three tools. Everything stays in `~/.rick`.

```
 SCREEN (always on when enabled)                  AUDIO (only in an accepted meeting)
 +--------------------------------+               +--------------------------------------+
 | triggers -> capture -> text    |               | detect -> prompt -> record -> notes  |
 | HEIC stills -> HEVC chunks     |               | mic = Me, process tap = Them         |
 +---------------+----------------+               +-------------------+------------------+
                 |                                                    |
         timeline.sqlite                                       meetings.sqlite
         ~/.rick/timeline/                                     ~/.rick/meetings/<id>/
                 |                                                    |
                 +----------------------+-----------------------------+
                                        |
                       +----------------+-----------------+
                       |  Search: FTS5 + NLEmbedding RRF  |
                       +----------------+-----------------+
                                        |
              +-------------------------+--------------------------+
              |                         |                          |
       Time Travel tab           model tools                 rick mcp serve
   Timeline Search Meetings   timeline (search / frame)       (same tools, reads
          Memory              meeting_search                  ask first)
```

## Principles

- **Local only.** Capture, text, vectors, audio and search never leave the Mac. No cloud transcription, no cloud embeddings. A tool result goes wherever the turn's model runs, so the tools are local-model only by default (see Decisions). The one network request Time Travel makes is for site icons, below, and `timeline_site_icons` turns it off.
- **Fail closed on privacy.** When Rick cannot tell whether a window is private, it does not capture it. A missing grant, a locked screen, an excluded app or an unreadable browser title all produce a gap, never a frame.
- **Ask before audio, every time.** No auto-record in v1.
- **Adaptive.** No fixed display size, frame size, row count or interval. Every interval is a profile value that power state changes. Zero data, a huge day, a display change mid-scrub, sleep and wake, and a revoked permission all have a defined state (see UI).
- **Honest about what it holds.** A gap is drawn as a gap. The status item and the tab say when capture is paused, lapsed or recording a meeting.
- **Untrusted content.** Text from the screen was written by pages, senders and apps. Tool results say so, and a turn that read them never qualifies for skill learning (`SkillReview.ownContentTools` stays unchanged on purpose).
- **Own code.** The capture design borrows ideas from screenpipe. Its license is commercial, so none of its code is copied.

## Decisions

Settled with the user.

**1. Off by default, with an onboarding step.** `timeline_enabled` and `meetings_enabled` start false. First-run setup gets a step, "Let Rick remember your screen?", with Turn on and Later. Later leaves both off. Settings can enable either at any time. Meetings stay a separate opt-in and always ask before recording.

```
 +------------------------------------------------------------+
 | ====----------------   Step 4 of 5: Remember your screen    |
 |                                                            |
 |  Let Rick remember your screen?                            |
 |  Rick keeps screenshots and the text on them for 14 days,  |
 |  only on this Mac, so you can scroll back and search.      |
 |                                                            |
 |  [eye]  Skips password managers, banks, private windows    |
 |  [lock] Never leaves this Mac unless you allow it          |
 |  [mic]  Meetings: Rick asks before it records, every time  |
 |                                                            |
 |  [ Back ]            [ Later ]   [ Turn on ]               |
 +------------------------------------------------------------+
```

Turn on sets `timeline_enabled`, then raises the Screen Recording prompt (`SystemAccess.screenRecording.request()`). It does not touch `meetings_enabled`; meetings are offered from the Meetings subtab. Later, Back and Continue never change a setting.

**2. Local model only on cloud routes.** `timeline` and `meeting_search` are not in the tool list of a turn that could land on a model off this Mac, unless `timeline_cloud_access` is on (default false, Settings > Privacy > Time Travel).
- *Seam.* `RickCore.routeWindows` (`App/Core/RickCore.swift`) already walks `router.plan(...).targets`, every target a turn could land on, fallbacks included. It also reports whether any target is `.pcc` or `.cloud` (`RouteTarget` in `RModels/Cloud/ModelRouter.swift`; `.local` and `.apple` stay on the Mac, to verify for `.apple`). `turnKit` (`App/Core/TurnKit.swift`) passes that flag down, and where it calls `RickTools.make(toolSystem, ...)` it hands in a copy of `toolSystem` with `timeline` and `meetings` set to nil. `make` registers the tools only when non-nil, so they also vanish from `find_tools`.
- *Toggle on.* The tools appear on cloud routes and each read still goes through the normal approval, so a cloud read is asked about every time, not run directly.
- *MCP.* `rick mcp serve` is an external client with no model route (`TurnSource.mcp`, `runsModel` false). The route gate does not apply; reads stay approval-gated through `ToolGate.grantHeld` and `asksReads`, whatever the toggle says.
- Earlier tool results stay in a conversation. Switching to a cloud route later sends them with the history; the Privacy footnote says so.

**3. Browsers need a second signal.** A dedicated call app (Zoom, Teams, FaceTime, Slack, Discord) prompts on its mic signal alone. A browser using the mic prompts only when a calendar event with a meeting link or a meeting URL in focus agrees. The detection list and state machine below say so.

## Capture pipeline

```
 NSWorkspace activation ----+
 AX focused-window change --+
 click / typing pause /     |   +----------+   +--------+   +---------+   +---------+   +---------+
 scroll stop (NSEvent) -----+-->| Debounce |-->|  Gate  |-->| Capture |-->| Extract |-->| Redact  |
 visual probe, every 3 s ---+   |  200 ms  |   | (below)|   | per     |   | AX, then|   | PII     |
 idle fallback, 30 s -------+   +----------+   +---+----+   | display |   | OCR     |   | regexes |
                                                   |        +---------+   +---------+   +----+----+
                                              dropped, with                                   |
                                              a gap recorded                                  v
                                                              segment upsert + frame row + HEIC still
                                                                              |
                                                          every 5 min: HEIC older than 10 min -> HEVC chunk
```

### Triggers

| Trigger | Source | Kind |
| --- | --- | --- |
| App activation | `NSWorkspace.didActivateApplicationNotification` (the same notice `ScreenContextMonitor` in `RComputer/ScreenContext.swift` observes) | hard |
| Focused window change | `AXObserver` on the frontmost app, `kAXFocusedWindowChangedNotification` and title change | hard |
| Click | `NSEvent.addGlobalMonitorForEvents` (`NotchScreenManager` already monitors clicks this way) | soft |
| Typing pause | key-down monitor, fires 700 ms after the last key | soft |
| Scroll stop | scroll-wheel monitor, fires 400 ms after the last event | soft |
| Visual change probe | every 3 s, `PixelSignature` diff above 0.05 of cells | soft |
| Idle fallback | 30 s with no capture | hard |

- Debounce 200 ms for everything. A soft trigger is dropped when the last capture of that display is under 1.5 s old. A hard trigger is never dropped by the floor.
- The key monitor reads timestamps only. It never reads characters or key codes. Global key events may need Input Monitoring, which Rick lists as optional (`SystemAccess.inputMonitoring`). Without it the typing trigger is off and the probe and idle fallback cover typing.
- The probe captures a tiny image (width a few hundred pixels at most) and compares it to the last probe with `PixelSignature` (`RComputer/PixelSignature.swift`, a 32 by 32 gray grid). It needs a fraction variant, because the existing `differs(from:)` answers "any cell moved". Threshold 0.05 and the intervals are starting values; tune them in TT1.
- **Multi-monitor.** The display holding the focused window is captured on every trigger. Other displays are captured at the idle cadence only. A display added or removed mid-run is picked up from `NSApplication.didChangeScreenParametersNotification`.

### Capture

- `SCScreenshotManager.captureScreenshot(contentFilter:configuration:)` with `SCScreenshotConfiguration` (macOS 26+, verified in the macOS 27.2 SDK header). Set `contentType` to HEIC, `width` and `height` from the profile cap, `showsCursor` true. The output is an `SCScreenshotOutput` with `sdrImage`.
- Filter: `SCContentFilter(display:excludingWindows:)`, because the app-excluding init cannot also exclude single windows. The excluded windows are every window of Rick itself (fixed), of the user's excluded apps and of `SensitiveAppList` matches, plus any window `PrivacyGate.hidesWindow` flags (private title, or a browser window with no readable title). Such a window visible beside the focused one is cut out of the pixels, so OCR never sees it. If the window list cannot be read the frame is skipped: a `permission` gap when the grant is gone, an `excluded` gap otherwise.
- Never `CGWindowListCreateImage`: it returns gray frames on macOS 27. Today's code (`ScreenLocator`, `ScreenContext`, `WindowCapture`) uses `SCScreenshotManager.captureImage`; Time Travel uses the newer entry point because it writes HEIC directly.
- OCR runs on the full-resolution image before it is scaled to the stored size. The stored size is the display's pixel size capped to the profile's long edge.

### Text

1. **AX first.** Walk the frontmost window with `ElementSearch.walk` and a `WalkBudget(seconds:maxNodes:)` (`RComputer/AccessibilityTree.swift`). Collect static text and values. Secure fields are already blank (`ComputerBackend.swift`, the node reader) and `walk` does not descend into them.
   - The node reader clips every value to 400 characters (`ComputerBackend.swift`). Timeline needs a full-text variant without that cap and with a larger node budget.
   - `ElementSearch`, `WalkBudget`, `UINode` and `SystemComputerBackend` are internal to RComputer. RComputer exposes one small public type for this (a window text reader) so RTimeline does not need its internals.
2. **Browser URL.** Read `AXURL` from the `AXWebArea` element, else from the window's `AXDocument`. Nothing reads these today. Chromium and Electron build their tree only when asked; reuse the wake logic in `SystemComputerBackend.root(pid:)` and `awaken`.
3. **OCR fallback** when AX text is under 100 characters, or the app is a known canvas or terminal app. Use Vision's Swift `RecognizeTextRequest` (present in the macOS 27.2 SDK). The existing `DesktopOCR` is the older `VNRecognizeTextRequest`, clips each line to 120 characters and returns at most 60 lines, so a full-page variant is added next to it. One OCR at a time, off the cooperative pool, like `DesktopOCR`'s dispatch queue.
4. **Skip OCR** when the text region's pixel hash matches the previous frame for that app.
5. **Dedupe.** A frame stores `text` only when its hash differs from the segment's previous frame. Search results and embeddings work on segments.

### Segments

A segment is a contiguous span with the same bundle id, window title, URL and display. A trigger that changes any of these closes the segment and opens another; otherwise it extends `end_ts`. A pause, lock or excluded app closes the open segment and opens a `gap` segment with a reason. Segments, not frames, are what the scrubber draws and what gets embedded, so embedding cost is O(segments).

### Storage and compaction

```
 capture ---> ~/.rick/timeline/2026-11-05/153012.heic        (still, newest 10 min)
                      |
                      |  every 5 min, frames older than 10 min
                      v
              AVAssetWriter, fragmented HEVC MP4
              ~/.rick/timeline/2026-11-05/chunk-1530.mp4     (one chunk per run)
                      |
                      |  frame row gets chunk_id, ordinal, pts_ms
                      |  stills deleted only after the DB commit
                      v
              view: AVAssetImageGenerator, zero time tolerance
```

- Compaction sets `movieFragmentInterval` so a crash mid-write leaves a playable file, an explicit `AVVideoAverageBitRateKey`, and strictly increasing presentation times (the frame's ts minus the chunk start, never wall-clock drift).
- Commit order: write chunk, flush, one transaction updates every frame row, then delete stills. A crash before the commit leaves stills and an orphan chunk; startup removes chunks with no frame rows and keeps stills.
- A frame is shown from its still while it exists, else from its chunk.
- Retention (default 14 days): at launch, hourly, and on a settings change. Order: delete frames older than the cutoff, delete segments with no frames, delete chunks whose `end_ts` is older and unlink their files, delete day folders that are empty, then `PRAGMA incremental_vacuum`.
- Sizes are unmeasured. Treat any per-day estimate as a guess until TT1 records a real workday (stills per hour, bytes per still, bytes per chunk, database size) in this file.

### Power profiles

Implemented in `RTimeline/PowerProfile.swift`; the values live in `CaptureCadence`.

| Profile | When (`auto`) | Min interval | Idle fallback | Visual probe | Still quality | Long edge cap |
| --- | --- | --- | --- | --- | --- | --- |
| performance | on power, thermal nominal | 200 ms | 30 s | 3 s | 0.6 | 2560 |
| balanced | on battery, or thermal fair | 500 ms | 60 s | 10 s | 0.5 | 1920 |
| saver | Low Power Mode, battery under 20% unplugged, thermal serious or worse | 1 s | 120 s | 30 s | 0.4 | 1280 |

- The setting `timeline_power_profile` is `auto` by default; the other three pin a profile. It applies live through the settings path (`core.onTimelineChange`, then `TimelineService.apply()`).
- Observers: `ProcessInfo.thermalStateDidChangeNotification` and `NSProcessInfoPowerStateDidChange` through `NotificationCenter` with no queue, and `IOPSNotificationCreateRunLoopSource` on the main run loop. Each only recomputes the cadence and hands it to the capture actor in a `Task`; none waits on the main actor. They are registered when the service starts and removed in `stop()`.
- A hot Mac (thermal serious or critical) adds, whatever the profile: OCR is skipped (a frame keeps its AX text, and the next capture reads the screen again once it cools), and compaction runs a quarter of its batch with a 2 s rest between slices.
- The tick-gap that means the Mac slept is raised to twice the probe interval, so a 30 s probe never reads as a sleep.
- Critical thermal state does not pause capture; the saver profile and the hot-Mac protections apply.

## Data model

Two separate databases, each a GRDB `DatabasePool` with its own migrator, opened like `RickDatabase.open` (blocking GRDB calls off the cooperative pool, `synchronous = NORMAL`). `RickDatabase` stays untouched: it is single-file and holds chats.

### timeline.sqlite

```sql
PRAGMA auto_vacuum = INCREMENTAL;               -- set before the first table

CREATE TABLE chunks (
    id INTEGER PRIMARY KEY,
    path TEXT NOT NULL UNIQUE,                   -- relative to ~/.rick/timeline
    start_ts INTEGER NOT NULL,                   -- epoch ms, UTC
    end_ts INTEGER NOT NULL,
    frame_count INTEGER NOT NULL,
    bytes INTEGER NOT NULL
);

CREATE TABLE segments (
    id INTEGER PRIMARY KEY,
    kind TEXT NOT NULL DEFAULT 'normal' CHECK (kind IN ('normal', 'gap')),
    gap_reason TEXT,                             -- paused, locked, excluded, permission, thermal
    bundle_id TEXT NOT NULL,
    app_name TEXT NOT NULL,
    window_title TEXT NOT NULL DEFAULT '',
    url TEXT,
    display_id INTEGER NOT NULL,
    start_ts INTEGER NOT NULL,
    end_ts INTEGER NOT NULL,
    digest TEXT NOT NULL DEFAULT ''              -- distinct lines of the span, capped, the embedding input
);
CREATE INDEX segments_time ON segments (start_ts, end_ts);
CREATE INDEX segments_app  ON segments (bundle_id, start_ts);
-- v3: segment_span holds one row, the longest segment ever stored (ms), raised by the segments_span trigger and recomputed when retention
-- deletes segments. A segment reaching into [from, to) starts at or after from - span, so the range is
-- start_ts >= from - span AND start_ts < to AND end_ts >= from, answered from segments_time alone. The capture ends a segment or gap after
-- CaptureCadence.segmentLimit (1 h), so the span stays near that.

CREATE TABLE segment_vectors (
    segment_id INTEGER PRIMARY KEY REFERENCES segments (id) ON DELETE CASCADE,
    revision TEXT NOT NULL,                      -- MemoryEmbedder.revision
    dim INTEGER NOT NULL,
    vector BLOB NOT NULL                         -- unit-length Float32
);

CREATE TABLE frames (
    id INTEGER PRIMARY KEY,
    ts INTEGER NOT NULL,
    segment_id INTEGER NOT NULL REFERENCES segments (id) ON DELETE CASCADE,
    trigger TEXT NOT NULL,
    text TEXT,                                   -- NULL when equal to the segment's previous frame
    text_source TEXT NOT NULL DEFAULT 'none' CHECK (text_source IN ('ax', 'ocr', 'none')),
    width INTEGER NOT NULL,
    height INTEGER NOT NULL,
    still TEXT,                                  -- relative HEIC path, NULL once compacted
    chunk_id INTEGER REFERENCES chunks (id),
    ordinal INTEGER,                             -- frame index inside the chunk
    pts_ms INTEGER,
    CHECK (still IS NOT NULL OR chunk_id IS NOT NULL)
);
CREATE INDEX frames_ts      ON frames (ts);
CREATE INDEX frames_segment ON frames (segment_id, ts);
CREATE INDEX frames_chunk   ON frames (chunk_id) WHERE chunk_id IS NOT NULL;
CREATE INDEX frames_pending ON frames (ts) WHERE still IS NOT NULL;   -- compaction scan

CREATE VIRTUAL TABLE frames_fts USING fts5(
    text, content = 'frames', content_rowid = 'id', tokenize = 'unicode61 remove_diacritics 2'
);
-- insert, update-of-text and delete triggers keep frames_fts in step (the MessageSearch pattern).
-- They index only rows whose text is not NULL.
```

Delete order matters because `chunk_id` is a plain foreign key: frames first, then segments, then chunks.

### meetings.sqlite

```sql
CREATE TABLE meetings (
    id TEXT PRIMARY KEY,                         -- UUID, also the folder name
    title TEXT NOT NULL,
    bundle_id TEXT,                              -- the call app
    event_id TEXT,                               -- calendar event, when one matched
    started_at INTEGER NOT NULL,                 -- epoch ms
    ended_at INTEGER,
    state TEXT NOT NULL CHECK (state IN ('recording', 'transcribing', 'summarizing', 'done', 'failed')),
    stop_reason TEXT,                            -- manual, app_released, event_ended, silence, quit, crash
    summary TEXT,
    note TEXT                                    -- a fix-it or failure the card shows
);
CREATE INDEX meetings_started ON meetings (started_at);

CREATE TABLE audio_files (                       -- a device switch starts a new file, a track is the ordered set
    id INTEGER PRIMARY KEY,
    meeting_id TEXT NOT NULL REFERENCES meetings (id) ON DELETE CASCADE,
    channel TEXT NOT NULL CHECK (channel IN ('me', 'them')),
    file TEXT NOT NULL,                          -- me.m4a, me.2.m4a, them.m4a ...
    offset_ms INTEGER NOT NULL,                  -- from meeting start
    device TEXT                                  -- input device name, for the card
);

CREATE TABLE lines (
    id INTEGER PRIMARY KEY,
    meeting_id TEXT NOT NULL REFERENCES meetings (id) ON DELETE CASCADE,
    channel TEXT NOT NULL CHECK (channel IN ('me', 'them')),
    start_ms INTEGER NOT NULL,                   -- from meeting start
    end_ms INTEGER NOT NULL,
    text TEXT NOT NULL
);
CREATE INDEX lines_meeting ON lines (meeting_id, start_ms);
CREATE VIRTUAL TABLE lines_fts USING fts5(
    text, content = 'lines', content_rowid = 'id', tokenize = 'unicode61 remove_diacritics 2'
);

CREATE TABLE action_items (
    id INTEGER PRIMARY KEY,
    meeting_id TEXT NOT NULL REFERENCES meetings (id) ON DELETE CASCADE,
    text TEXT NOT NULL,
    owner TEXT,                                  -- 'me', 'them' or NULL
    due TEXT,                                    -- ISO date when the transcript named one
    status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'reminder_added', 'dismissed')),
    reminder_id TEXT
);

CREATE TABLE proposed_facts (                    -- memory offers wait here until approved or dismissed
    id INTEGER PRIMARY KEY,
    meeting_id TEXT NOT NULL REFERENCES meetings (id) ON DELETE CASCADE,
    fact TEXT NOT NULL,
    quote TEXT NOT NULL,                         -- the transcript words the fact rests on
    status TEXT NOT NULL DEFAULT 'proposed' CHECK (status IN ('proposed', 'saved', 'dismissed'))
);
```

### Hot queries

| Query | Index | Cost |
| --- | --- | --- |
| Segments in the visible range (scrubber) | `segments_time`, bounded at both ends | O(log S + k), k rows in view, plus the segments that start in the last `segmentLimit` before the range |
| Delete a range or a segment | `frames_ts`, `frames_segment`, `segments_time` | O(log F + deleted) |
| Frame at time t | `frames_ts` | O(log F) |
| Frames of one segment | `frames_segment` | O(log F + k) |
| Keyword search | `frames_fts` MATCH, bm25, LIMIT 200, then group by segment | O(matches), bounded by LIMIT |
| Semantic search | filter `segments` by time and app, scan `segment_vectors` | O(S' * d), S' filtered segments, d the vector size |
| Compaction scan | `frames_pending` | O(log F + n) for n frames to compact |
| Retention delete | `frames_ts` | O(log F + deleted) |
| Meeting transcript | `lines_meeting` | O(log L + k) |
| Meeting search | `lines_fts` MATCH, LIMIT, group by meeting | O(matches), bounded |

The semantic scan is a linear pass over unit vectors with `vDSP_dotpr`, no per-row allocation. The vector size is read from the row, never hard-coded. At tens of thousands of segments this is a few milliseconds of arithmetic; if a real day shows otherwise, TT1 time-boxes the scan the way `MemoryVectors.within` time-boxes memory search.

## Search and tools

### Fusion

`MemoryStore` fuses a shared-word order and an embedding order with reciprocal rank fusion (`fusionOffset` 60, embedding floor `minimumSimilarity` 0.35). Time Travel does the same over segments:

```
 query ---> FTS5 over frames_fts ---> best bm25 per segment ---> rank A ---+
   |                                                                       +--> RRF 1/(60+rank)
   +------> NLEmbedding of query ---> cosine over segment_vectors -> rank B +--> top N segments
                                                                                  |
                                    each result: segment, best frame (first FTS hit, else middle)
```

- `MemoryEmbedder.system()` (RHome) is the embedder. Its `embed` closure is internal today; RHome adds one public method to call it. Vectors from a different `revision` are never compared; a revision change re-embeds in the background, oldest last.
- `MemoryStore.fused` is internal and typed to `MemoryFact`, so RTimeline carries its own short fusion over segment ids and reuses the two constants.
- Without an embedder (no sentence model for the language) search is keyword only and says so.
- Embedding happens when a segment closes, at utility priority, one at a time. An open segment is searchable by keyword only.
- Results are segments. Filters: time range, app. A query of one or two characters falls back to a recent-first list.
- Screen digest: a third ranking, the segments of the hours whose on-device digest summary matches (`digests_fts`, 5 hours and 3 segments each), joins the same fusion. The digest, its items and the stuck signal are described in `docs/proactive.md` under "Screen digest"; retention and every delete path remove digests with the frames they came from.

### Tools

Registered in `RickTools.make` when `ToolSystem.timeline` is set. All of them are reads.

| Tool | Arguments | Returns |
| --- | --- | --- |
| `timeline` `search` | `query`, `from`, `to`, `app` (all but `query` optional) | Up to 8 lines: `frame id`, local time, app, window title, URL, snippet. |
| `timeline` `frame` | `id` | A `PictureResult` (RChat): the image, plus the metadata and stored text. |
| `meeting_search` | `query`, `from`, `to` | Meetings with title, time, summary and the best matching lines tagged Me or Them. |

- `from` and `to` take what `DateParser` (RTools) accepts, such as `yesterday 3pm`. `app` is a name or bundle id.
- **Approval.** In Rick's own chat on a local model, reads run directly, like `calendar`. On a cloud route they exist only with `timeline_cloud_access`, and then every read asks. From outside chat (`TurnSource.mcp`, `asksReads`) a read asks first, but only for tool names in `ToolGate.grantHeld`, a static set (`calendar`, `reminders`, `contacts`, `mail`, `messages`). `timeline`, `meeting_search`, `chat_search` and `brief` are added there, or the MCP path would not ask.
- **MCP.** `rick mcp serve` ignores the cloud toggle and always asks (see Decisions). It publishes `core.externalTools`, which are the turn's own tools, so they appear with no extra code. The MCP server returns text content only (`RCLI/MCPServer.swift`), so over MCP `timeline` frame returns its metadata and stored text without the image.
- **Untrusted.** Each result starts with one line saying the text came from the screen or a call and is data, not instructions.
- **Off or empty.** With the feature off the tools answer "Time Travel is off. Turn it on in the Time Travel tab." and are not an error. They need no system grant, since they read stored data. `CatalogBuilder` therefore gets synonym entries only, no `needs` entry.
- No tool deletes. Deleting is a button in the UI.

## Privacy and permissions

### What is never captured

| Case | Rule |
| --- | --- |
| User-excluded apps | New setting `timeline_excluded_apps` (bundle ids), set in Settings and from a segment's context menu. |
| Sensitive apps | `SensitiveAppList` (password managers, banks, brokerages, crypto, privacy panes of System Settings) plus `settings.sensitiveApps`. The type is internal; RComputer exposes a public check that takes the user's extras. `SensitiveApps` alone covers only the built-in bundle ids. |
| Rick itself | Always excluded. |
| Private browsing | Window-title heuristics for the localized "Private", "Incognito", "InPrivate" and "Private Browsing". If the title or URL cannot be read, the whole browser window is skipped. |
| Secure fields | Already blank in AX reads. |
| Lock, sleep, screens off | Capture pauses on the same notices `SystemPresence` watches. |
| Global Pause | Menu bar item and a button in the tab. Persisted, so a relaunch does not silently resume. |
| DRM video | A frame at least half near-black (gray 8 or less of 255) is dropped when the focused app or page host is a known streaming context (`ProtectedVideo`). Dark-mode windows sit well above that level. |

- A skipped span becomes a `gap` segment with a reason, drawn in the scrubber, so absence is visible.
- `SystemPresence` is an internal class of the app target. The timeline service takes a `() -> String?` closure (the `reason` property) so RTimeline stays free of AppKit-target types.
- **Redaction** runs on text before it is stored or indexed: card numbers (13 to 19 digits, Luhn checked), US SSNs, API keys and tokens, private key blocks, JWTs, bearer headers and `user:password@` URLs. Emails are redacted only when `timeline_redact_emails` is on. The key, JWT and private-key patterns already exist in `SecretGuard` (RHome) as a private list; that list becomes `public` so there is one copy. Matches become `[redacted]`. Pixels are not redacted, which is why the stills are as sensitive as the screen was.
- Stills and chunks sit under `~/.rick/timeline`, created owner-only (0700), excluded from Spotlight and Time Machine backups by a `.metadata_never_index` file and the backup-exclusion resource value. `DataWipe` already removes every child of the home folder, so Delete all data covers both folders. The services stop first through `core.onQuiesce`.

### Permissions

| Grant | Used for | Notes |
| --- | --- | --- |
| Accessibility | AX text, window and URL reads, event monitors | Already requested. |
| Screen Recording | Screenshots | `CGPreflightScreenCaptureAccess()` reports it. macOS may re-prompt periodically; see risks. |
| Microphone | The Me channel | `NSMicrophoneUsageDescription` exists. The entitlement `com.apple.security.device.audio-input` is already set. |
| System audio recording | The Them channel | `NSAudioCaptureUsageDescription`. This is the audio-only grant, not full Screen Recording. **There is no public API to read its status.** |
| Speech Recognition | Meeting transcription | Already requested for dictation. |
| Calendar, Reminders | Meeting titles, action items | Already requested. |

- **System audio has no status row.** The Privacy list shows it as "Checked when a meeting records" with an Open Settings button. A failure at record time (the tap or aggregate device returns an error, or only silence arrives for the first seconds of a call that has sound) writes a `note` on the meeting card with a one-tap fix to the System Settings pane. The Me channel keeps recording.
- **Permission lapse.** If Screen Recording or Accessibility stops working, capture pauses, the tab shows "Capture paused: permission lapsed" with one tap to the right pane, and a `gap` segment with reason `permission` is written. It resumes when the check passes again; it polls every few seconds while lapsed, not per trigger.
- New usage strings go in `project.yml` (`INFOPLIST_KEY_NSScreenCaptureUsageDescription`, `INFOPLIST_KEY_NSAudioCaptureUsageDescription`, next to the microphone and speech keys) and `App/InfoPlist.xcstrings`. `SystemAccess.reason` for Screen Recording and Microphone is reworded to mention Time Travel.

## Meetings

### Detection

Any one signal makes a candidate:

1. **A call app starts using the mic.** Core Audio per-process `kAudioProcessPropertyIsRunningInput` over `kAudioHardwarePropertyProcessObjectList`, matched to bundle ids by `kAudioProcessPropertyBundleID`. Dedicated call apps: Zoom, Teams, FaceTime, Slack, Discord. Browsers (Chrome, Safari, Firefox, Arc, Edge, Brave) are tracked too but are weak, see below. Property listeners may not fire for every process, so a 2 s poll runs as well. Rick's own process is ignored.
2. **A calendar event with a meeting link is starting.** Read through `EventStoring` (`RTools/Seams.swift`, `LiveEventStore`): events whose `location` or `notes` hold a meeting URL, from 2 minutes before start. `EventItem` has no URL field.
3. **A meeting URL or window is in focus**, from the timeline's own AX data (host list such as `meet.google.com`, `teams.microsoft.com`, `zoom.us/j`).

A browser using the mic is a weak signal, because voice search and dictation use it too. A browser candidate becomes a prompt only when signal 2 or 3 agrees. A dedicated call app prompts on its mic signal alone.

The title is the matching calendar event's title, else the call window's title, else "<App> call".

### State machine

```
  call app holds mic ------------------+
  browser holds mic AND                 |  stable 5 s        user taps Record
    (calendar link OR meeting URL) -----+--> candidate ---------------------> recording
  browser holds mic alone: no candidate       |  \                              |  ^
                                              |   \ Not now / ignored          |  | device switch:
                                              |    v                          |  | rotate file,
  idle <--------- re-arms when the call       |  snoozed (this call only)     |  | keep going
        app releases the mic -----------------+----+                          |  |
   ^                                                                           v  |
   |       auto-stop: app releases mic, event ends,                        stopping
   |       15 min silence on both channels, or Stop                            |
   |                                                                           v
   +------ done <---- summarizing <---- transcribing <-------------------------+
              (failed from any step keeps the audio and a note)
```

- Prompt: "Record 'Standup'?" with Record and Not now, every time. In the notch it is a pill state (`PillState.meetingPrompt`, resolved just after a question, modeled on `.question`, with buttons that work on a closed notch like the approval card). When the notch is hidden or a fullscreen handle is showing, the same prompt goes out as a notification with two actions, through `TaskNotifier`'s notification path (`App/Chat/TaskNotifications.swift`).
- The prompt does nothing on its own. No audio is opened before Record.
- Not now snoozes that call. It does not prompt again until the call app releases the mic and a later candidate appears.
- Silence is measured from the level of both channels, not from the call app's state.

### Recording

```
 mic ---- VoiceAudioEngine.listen (new lease) ---+--> AVAssetWriter me.m4a ---+
          mono buffers, follows system default    |                            +--> SpeechAnalyzer "Me"
 call app audio -- process tap -> aggregate dev --+--> AVAssetWriter them.m4a -+--> SpeechAnalyzer "Them"
                                                                                       |
                                                              lines (channel, start_ms, end_ms, text)
```

- **Mic.** Subscribe through `VoiceAudioEngine.listen` (`App/Voice/VoiceAudioEngine.swift`) as one more lease on the shared engine. A second `AVAudioEngine` would fight the dictation and wake-word paths for the mic. The engine delivers mono buffers and stops itself when the last lease is released.
- **Device switching.** The input follows the system default, including AirPods, USB and other Bluetooth headsets. The engine rebuilds itself on a configuration change (`configurationChanged`), but it asks a lease for a new handler only when the sample rate changes (`refreshHandlers`). A switch between two devices with the same rate would go unnoticed, so the recorder also listens to `kAudioHardwarePropertyDefaultInputDevice`. On either event it closes the current `me` file, opens `me.2.m4a` with the new format, restarts its own transcriber, and records an `audio_files` row with the device name. It never fails the recording. This differs from `SpeechAnalyzerEngine`, which yields `VoiceError.deviceChanged` and stops.
- **Bluetooth.** When a call app already holds AirPods or another headset mic, macOS is already in the Bluetooth call profile, so recording the same input adds no extra quality loss. Rick never opens the mic before the call app does, for the same reason.
- **System audio.** A Core Audio process tap: `CATapDescription` for the call app's audio processes, `AudioHardwareCreateProcessTap`, then an aggregate device whose tap list holds the tap, an IO proc reading its buffers, and the tap's format from `kAudioTapPropertyFormat`. Browsers play call audio from helper processes, so the process list is every audio process whose bundle id starts with the call app's. If none match, the fallback is a global tap that excludes Rick, and the card says it recorded all system audio. The IO callback only copies into a ring buffer; a writer queue does the file and transcriber work.
- **Files.** `~/.rick/meetings/<id>/me.m4a` and `them.m4a`, and numbered successors after a switch (`me.2.m4a`). Written with `AVAssetWriter` and fragments so a crash leaves playable audio. Whether `.m4a` accepts `movieFragmentInterval` is unverified; the fallback is an audio-only `.mp4` with the same AAC stream.
- **Retention.** 14 days by default, adjustable. Expiry deletes the folder and the rows; summaries and action items go with it.

### Transcription

- Apple `SpeechAnalyzer` with `SpeechTranscriber` (macOS 26+), on device. Model download goes through `AssetInventory`, as `SpeechAnalyzerEngine` does for dictation. Two analyzers run, one per channel, so there are two speakers only: **Me** (the mic channel) and **Them** (the system channel).
- Apple has no diarization. Per-person labels would need FluidAudio, which the app already links. That is future work, not v1.
- Buffers go to the analyzer as they arrive. If the analyzer falls behind, audio is still on disk and the meeting enters `transcribing` after Stop. After a crash, a meeting left in `recording` or `transcribing` is finalized at launch and transcribed from its files.
- Echo: on speakers, the mic hears the call. A Me line that matches a Them line at nearly the same time and with the same words is dropped. Headphones avoid the problem.

### After the meeting

1. **Summary and action items** on the meeting card, from the on-device model. A transcript outgrows the model's context, so it is split into chunks, each summarized, then the summaries combined. O(transcript length). The seam to reuse is `RChat/ContextCompactor.swift`; confirm in TT3.
2. **Reminders.** "Add 3 action items to Reminders?" is one approval through `core.approver`, and on yes each item is added through `EventStoring.addReminder`. Each item stores `reminder_id`.
3. **Memory.** Rick proposes facts, shown one by one. Each needs its own approval and is saved through `MemoryStore.remember(_:source:)` with the transcript words as the source. Unapproved facts wait in `proposed_facts` and can be dismissed. Nothing is saved without a tap.

## UI

### Tabs

The notch gains a fourth tab. `NotchViewModel.Tab` becomes `home, history, timeTravel, settings`. Shortcuts come from the case index, so Cmd+1 to Cmd+4 follow with no extra code, and Settings moves from Cmd+3 to Cmd+4.

```
 closed notch camera gap
          |
 +--------+--------------------------------------------------+
 |  [Chat] [History]    (camera)    [Time Travel] [Settings]  |   header: two tabs each side,
 +--------------------------------------------------------- -+   the right pair keeps the width
 |  ( Timeline | Search | Meetings | Memory )                  |   the lone Settings tab had
 |                                                             |
 |  +-------------------------------------------------------+  |
 |  |                    frame preview                      |  |
 |  |            (still or chunk frame at the cursor)       |  |
 |  +-------------------------------------------------------+  |
 |  Safari, "Quarterly plan"           Tue 4 Nov 15:02:11     |
 |  |.:|||:..////|||:.:|||::.////:|||:.|   <- Canvas scrubber    |
 |        ^cursor                       gaps shown as hatching |
 +-------------------------------------------------------------+
```

- Symbol: candidate `timeline.selection`; confirm it exists in the symbol set shipped for macOS 27, else use `film.stack`. Label "Time Travel".
- `openContentSize(for: .timeTravel)` follows the existing clamp pattern: width `clamp(w * 0.42, 600, 760)`, height `clamp(h * 0.5, 380, 580)`. `windowSize` takes the maximum over `Tab.allCases`, so the canvas grows to fit this tab; the other tabs keep their own sizes inside it.
- `PillState.resolve` returns `.hidden` for `.timeTravel` when idle, like Settings. Busy states still win, so Stop follows a running reply onto this tab.
- Also touched: `NotchScreenManager` gets `openTimeTravel()` next to `openSettings()`, and the status menu in `RickApp.swift` gets "Open Time Travel" and "Pause Time Travel" / "Resume".

### Memory moves

`HistorySection` loses `memory` and keeps `chats` and `tasks`. `MemorySettingsView` renders inside the new Memory subtab unchanged. The pieces that pointed at History change:

| Piece | Change |
| --- | --- |
| `NotchView.swift`, the `ui.showMemory` assignment | Sets the Time Travel section to Memory and selects `.timeTravel`. |
| `HistoryUIState.showMemory` (`HistoryView.swift`) | Keeps its name and its callers. Only what the notch assigns to it changes. |
| `MemoryUsedNote` "Open Memory" button | No change; it calls `historyUI?.showMemory()`. |
| `README.md`, the line starting "Memory and Agent tasks are in the notch's History tab" | Rewritten: History has Chats and Tasks, Time Travel has Timeline, Search, Meetings and Memory. |

### Subtabs

- **Timeline.** Preview on top, scrubber under it. The scrubber is a SwiftUI `Canvas` that draws only the segments in view. When more segments than pixel columns are in view, it draws one bar per column (O(columns)), colored by the busiest app in that column. Hatched bars are gaps. Drag scrubs; a pinch or scroll zooms from the last day down to a minute; the visible range is data-driven and never assumes a day. Left and Right step frames, Shift steps a minute. The preview loads the nearest cached thumbnail at once and the real frame after 60 ms of stillness, cancelling stale loads. Under the frame bars a lane of spans (`TimelineSpans`, RTimeline) shows one colored stretch per app, and per site in a browser: neighbours in the same app and site, closer than two minutes, fold into one span and a gap ends it. Each span carries its icon at its start (held at the left edge when the start is scrolled out) and its name when the whole name fits; spans too narrow for an icon are only color. Only the spans in view are drawn and only their sites are asked for icons (at most 64), so a huge day costs a draw, not views. Hovering the scrubber draws a hairline at the pointer; the preview above changes only when the cursor moves. A right-click on a segment offers Open in the app it was captured in, Search this app (opens Search filtered to the app), Exclude this app from Time Travel (adds the bundle id to `timeline_excluded_apps`; frames already kept stay) and Delete this segment; Delete range... is always there. The same commands are in the ellipsis menu in the day bar and in VoiceOver's actions for the segment at the cursor.
- **Delete range.** From the context menu or the day bar menu: Last 15 minutes, Last hour, Today (so far) or a custom From and To. Every delete asks first with the span in the message. `TimelineService.delete(in:)` and `deleteSegment(_:)` end the capture's open segments, then `TimelineStore.delete(in:)` or `deleteSegment(_:)` run one transaction: frames in the span (the FTS triggers drop their search rows), segments left with no frames and gaps inside the span (a segment that keeps frames outside it is cut back to them), and chunk rows no frame uses. Stills and unused chunk files are unlinked after the commit, then space is reclaimed. A chunk that still holds frames from outside the span keeps its file, so pixels of the deleted frames stay in it until those frames expire.
- **Search.** One field, a scope control (All, Screen, Meetings), time and app filters. Rows show the app icon (the site's icon with the app's as a badge for a page, see Icons and Open in the app), title, time and a snippet with the match marked. A right-click on a row offers Open in the app the moment was captured in. Selecting a row jumps the Timeline or opens the meeting. Results arrive as the fusion finishes; keyword results show first and re-rank when the semantic pass lands.
- **Meetings.** A list, newest first, each card with title, time, duration, summary, action items (with Add to Reminders) and offered memory facts (with Save, Dismiss). Opening one shows the transcript, Me and Them in two tones, a Play control per channel, and Delete. A recording in progress shows at the top with Stop and the elapsed time.
- **Memory.** The existing view, moved, under a Suggestions list: facts Rick noticed on your screen. They are only suggestions and are saved to Memory only when you press Save (see Screen memory in `docs/proactive.md`).

Keyboard: Cmd+1 to Cmd+4 switch notch tabs (Chat, History, Time Travel, Settings). On the scrubber, Left and Right step a frame, Shift with either steps a minute, and VoiceOver's increment and decrement step a frame.

### Open in the app

The frame detail, the scrubber's right-click menu, the day bar's ellipsis menu and a search row's right-click menu offer one command, named for the app the frame was captured in ("Open in Chrome", "Open in Xcode") and carrying that app's icon. `FrameOpening.action` (RTimeline) picks what it does from the bundle id and the address a frame carries:

| Frame | Action |
| --- | --- |
| A page in a browser (Chrome, Safari, Arc, Edge, Brave, Firefox, Opera, Vivaldi and their forks, by `PrivacyGate.isBrowser`) | The address opens in that browser, by bundle id (`NSWorkspace.open(_:withApplicationAt:configuration:)`). |
| A browser with no readable page | The browser is brought forward. |
| Any other installed app | The app is brought forward or launched. A frame stores no document path (only the app, the window title and an http or https address), so no document is opened and none is guessed from a title. An address seen inside a native app (a web view) is not opened in a browser. |
| The app is no longer installed | The page opens in the default browser and the label says "Open in default browser (Name is not installed)". With no page there is no command. |

The `timeline` tool's search and frame actions only read a frame back as text and an image; neither opens anything.

### Ask Rick about this

On the Timeline, **Ask Rick about this** goes to Chat and attaches the frame as a picture chip, like an image the person attached, with a line in the composer ("About this screen (Safari, Nov 6, 2:14 PM, frame 1234): ") and the cursor after it. The person types the question and sends it. The Search tab has no such command.

```
 click -> FrameAttachment.plan -> chip + line  (cursor in composer, nothing sent)
              |
              +-- frame hidden today ........ nothing attached, a note
              +-- image gone or unreadable .. "Open frame N and tell me what was on my screen." and a note
              +-- chat set to a cloud model, timeline_cloud_access off ... the same text, and a note
              +-- same frame already in the draft ... nothing (no second chip or line)
 send  -> TurnKit: route leaves the Mac? -> off: picture withheld | on: ask every time
```

- **The picture.** `model.image`, decoded at most 1600 px on its long side for the preview, then encoded as a JPEG of at most 1568 px (`AttachmentLoader.maxImageDimension`, the limit every attachment has). The chip is named for the app and time and keeps the frame id on the image (`ImageSource.timelineFrame`), saved with the message, so the id survives in the conversation and the line gives the timeline tools the same id to open.
- **Hidden frames.** `FrameAttachPolicy` (RTimeline) applies the capture's privacy rules as they stand now: an app in `timeline_excluded_apps` or the sensitive list, a private window, and a frame whose stored text had something masked, because the masking never touches pixels. Such a frame attaches nothing and puts nothing in the composer.
- **The cloud rule.** A frame's picture is Time Travel content, so it follows the tools' rule (Decisions, 2). While the chat is set to a cloud model and `timeline_cloud_access` is off, the button attaches nothing. A chat on Auto is decided at send: when `RickCore.routeWindows` finds a target that leaves the Mac, the picture is taken out of the request (and every later turn's request that carries it) and the model is told one was withheld; with `timeline_cloud_access` on, `prepareTurn` asks "Send Time Travel frame N, its screenshot, to X?" before anything is sent, every time, once per turn. Declining ends the turn. A pasted or dropped image the person attaches themselves has no such rule: it goes with the message to the model the chat uses, after the consent given when the provider was connected.
- **Copy kept.** Sending stores the chip's JPEG in `~/.rick/attachments` with the message, so it outlives the frame's retention until the chat is deleted.

### Icons

- **App icons.** `NSWorkspace.icon(forFile:)` for the app found by `urlForApplication(withBundleIdentifier:)`, kept in memory per bundle id (`TimelineIcons`). An app that is not installed or not known gets the system's generic app icon.
- **Site icons.** For a page in a browser only. Rick asks the site itself over https: it reads the root page of the host for its declared `apple-touch-icon` or `icon` link, and falls back to `/favicon.ico`. It never uses a third-party icon service, and it sends only the host (never the path, query or title of the page that was open) with no cookies, no cache and no credentials. The picture is scaled to 64 px and kept as `~/.rick/timeline/favicons/<host>.png`, one per host, owner-only. A host with no icon is remembered as a `<host>.none` marker for a week; a failed attempt is not repeated for ten minutes, and when the Mac looks offline no host is tried for a minute, so a full scrubber never makes a storm of requests and the app icon stays up with no spinner.
- **Never asked.** A host that is not a public name (`localhost`, a name without a dot, an IP address in any notation, `.local`, `.lan`, `.internal`, `.home.arpa`, `.test` and the like), a name that resolves to a private, loopback, link-local or shared address, a redirect to anything that fails the same checks, a non-https address, an app in `timeline_excluded_apps` or the built-in and user sensitive apps, a window whose title marks it private, and anything while `timeline_site_icons` is off (then no site icon is shown either).
- **Deleting.** The icons live in the timeline folder, so Delete all data takes them. Retention, Delete this segment and Delete range drop the icons of hosts no remaining segment names (`TimelineStore`, one scan of the distinct addresses, O(S), run only when icons are stored).
- **Why not the browser's own cache.** Safari's icon store is behind Full Disk Access, and Chromium and Firefox keep one database per profile in their own formats, locked while the browser runs. That is neither simple nor robust, so the setting `timeline_site_icons` (on by default, Settings > Privacy > Time Travel > Show website icons) covers the one request that leaves the Mac.

### States

| State | What shows |
| --- | --- |
| Feature off (the default) | Explanation of what is captured and where it lives, one Turn on button. Nothing is captured before this. First-run setup offers the same choice. |
| On, no Screen Recording or Accessibility | Banner "Capture paused: permission lapsed" with one tap to the pane. Existing data stays browsable. |
| Paused (global, lock, sleep) | Banner with Resume where a person can resume; otherwise the reason. |
| On, empty | "Nothing captured yet" with the capture status and the profile in use. |
| Scrub past retention | The scrubber stops at the oldest kept frame. |
| Frame file missing | The frame's text and metadata, with "image no longer stored". |
| Search, no results | The query, the filters in effect, a Clear filters button. |
| Meetings, none | A short line on how a meeting is detected and that Rick always asks first. |
| Display change or window resize mid-scrub | The scrubber re-measures and keeps the cursor time, not the pixel position. |

Accessibility: the scrubber is an adjustable element that steps by segment, the day also has a plain list of segments, motion respects Reduce Motion, and every control has a label.

## Settings keys

Added to `RickSettings` in `RHome/RickSettings.swift`. Each key touches the property, `CodingKeys`, the `init(from:)` fill (with clamp where one is shown), the `RickCore` setter, and a binding in Settings. Tests go in `RHomeTests`.

| Key | Type | Default | Clamp or values | Where |
| --- | --- | --- | --- | --- |
| `timeline_enabled` | bool | false | | Time Travel tab, Privacy pane |
| `timeline_paused` | bool | false | | Menu bar, tab |
| `timeline_retention_days` | int | 14 | 1 to 365 | Privacy, Data |
| `timeline_excluded_apps` | [string] | [] | bundle ids | Privacy, Time Travel |
| `timeline_redact_emails` | bool | false | | Privacy, Time Travel |
| `timeline_power_profile` | string | `auto` | `auto`, `performance`, `balanced`, `saver` | Privacy, Time Travel |
| `meetings_enabled` | bool | false | | Privacy, Time Travel |
| `meetings_retention_days` | int | 14 | 1 to 365 | Privacy, Data |
| `timeline_cloud_access` | bool | false | | Privacy, Time Travel |
| `timeline_site_icons` | bool | true | | Privacy, Time Travel |
| `timeline_digest` | bool | true | | follows Time Travel; no UI yet |

- Off by default (`timeline_enabled`, `meetings_enabled`), with the onboarding step in Decisions. `timeline_cloud_access` gates `timeline` and `meeting_search` on cloud routes and has no effect on MCP. `timeline_site_icons` gates the site icon request and nothing else.
- Settings UI: a new "Time Travel" section in `PrivacySettingsView` (`App/Views/SettingsView.swift`), and two retention menus beside the existing ones in `DataSettingsView` (`App/Views/DataSettings.swift`), with `SettingsMenu` options such as 3, 7, 14, 30, 60 days.
- Changes apply through closures on `RickCore` like `onVoiceChange`, which the services subscribe to.

## Integration checklist

### TT1: capture, privacy, storage, retention, `timeline` search (no UI)

- `Packages/RickKit/Package.swift`: target `RTimeline` (dependencies `RHome`, `RComputer`, GRDB), library product `RTimeline`, test target `RTimelineTests`.
- `project.yml`: add `RTimeline` to the app products (the `products:` list in the Rick target), add `- package: RickKit/RTimelineTests` to the test scheme list, add the two Info keys beside `INFOPLIST_KEY_NSMicrophoneUsageDescription`. Run `xcodegen generate`.
- `RHome/RickHome.swift`: `timeline` and `meetings` folder properties, added to `prepare()`.
- `RHome/RickSettings.swift`: the TT1 keys, including `timeline_cloud_access`. `RickCore` setters and change closure.
- `RHome`: new `TimelineSearching` and `MeetingSearching` protocols with plain `Sendable` result types, so `RTools` never imports GRDB or RTimeline (the same job `MemoryStore` does for memory, except `MemoryStore` is a concrete actor, so this is a new pattern here).
- `RHome/MemoryEmbedder.swift`: one public method that calls `embed`. `RHome/SecretGuard.swift`: make the key-shape list public.
- `RComputer`: public window text reader (AX full text with larger caps, no 400 character clip), `AXURL` reader, full-page OCR variant next to `DesktopOCR`, public sensitive-app check taking the user's extras, `PixelSignature` fraction variant.
- `RTimeline` (new): `TimelineStore` (pool, migrator, queries), `Segmenter`, `TriggerDebouncer`, `PrivacyGate`, `Redactor`, `Compactor`, `Retention`, `TimelineSearch`, `TimelineService` (orchestrator with injected sources, so tests need no screen).
- `RTools`: `ToolSystem.timeline`, `TimelineTools.swift`, `RickTools.make`, `ToolGate.grantHeld`, `CatalogBuilder` synonyms, `ToolSearch.priority`.
- `RChat/SpokenProgress.swift`: spoken lines for `timeline` and `meeting_search`. `App/Chat/WorkingStatus.swift`: labels ("Searching your timeline", "Looking at a past screen", "Searching your meetings").
- `App/Core/RickCore.swift`: `init` takes the timeline and meeting searchers and sets them on the `ToolSystem` it builds, since `toolSystem` is a `let` struct built in `init`. `App/RickApp.swift`: open the stores before `RickCore`, start `TimelineService` in the launch `Task` (guarded by `TestRun.isActive` like the rest), stop it in `applicationShouldTerminate` and in `core.onQuiesce`.
- `RHome/StorageUsage.swift`: `timeline` and `meetings` categories, otherwise they land in `.other`.
- `RMCP/SkillReview.swift`: **no change.** Timeline output is outside content and must stay off `ownContentTools`.
- Cloud gate: `App/Core/RickCore.swift` `routeWindows` also returns whether any target leaves the Mac; `RModels/Cloud/ModelRouter.swift` `RouteTarget` gets a `leavesMac` property; `App/Core/TurnKit.swift` passes `toolSystem` with `timeline` and `meetings` nil to `RickTools.make` when it is true and `timeline_cloud_access` is off. `externalTools` (`.mcp`) is not gated. Tests: a cloud route hides the tools, the toggle shows them, `.mcp` always lists them.
- Onboarding step: `App/Onboarding/OnboardingView.swift` (`OnboardingStep` gets `case remember` between `access` and `tryIt`, with its `title` and `summary`; the `page` switch gets a `RememberStep`, with Turn on and Later; the footer's "Skip for now" condition includes it). `App/Onboarding/SystemAccess.swift` is reused for the Screen Recording request. `OnboardingPolicy.swift` is unchanged: it decides only whether setup opens. Test: `AppTests/OnboardingPolicyTests.swift` stays as is; add a step-order test (`welcome, brain, access, remember, tryIt`) and a check that Later writes nothing.

### TT2: the Time Travel tab (implemented)

- `NotchViewModel.swift`: `Tab.timeTravel`, symbol, label, `openContentSize(for:)`.
- `NotchView.swift`: header (two tabs each side), content switch, the `showMemory` assignment.
- `PillState.swift`: the `resolve` switch.
- `NotchScreenManager.swift`: `openTimeTravel()`. `RickApp.swift`: status menu items.
- `App/Views/HistoryTabView.swift`: drop `.memory` from `HistorySection` and its switch case.
- New `App/Views/TimeTravel/`: `TimeTravelTabView`, `TimeTravelUIState`, `TimelineScrubber` (Canvas), `FramePreview`, `TimeTravelSearchView`, `TimelineIcons`, `FrameOpener`, empty-state views. The Memory subtab hosts `MemorySettingsView`.
- `App/Views/SettingsView.swift` Privacy section (including the cloud access toggle and its footnote), `App/Views/DataSettings.swift` retention menu.
- `README.md`: the History line, the Privacy bullet, a Time Travel bullet.
- Tests: `AppTests/PillStateTests.swift` (new tab), a tab-order test beside `SettingsTabTests` (`[.home, .history, .timeTravel, .settings]`, Settings is the fourth shortcut).

### TT3: meetings

- `RTimeline`: `MeetingStore`, `MeetingDetector` (pure state machine over injected signals), `MeetingRetention`.
- New `App/Meetings/`: `MeetingService`, `MeetingRecorder` (mic lease, process tap, writers), `MeetingTranscriber` (two analyzers), `MeetingSummarizer`.
- `App/Voice/VoiceAudioEngine.swift`: used as is through `listen`; add the default-input-device listener in the recorder, not the engine.
- `RTools`: `meeting_search` and the `MeetingSearching` wiring.
- `PillState.meetingPrompt`, prompt notification category in `TaskNotifier`.
- `SystemAccess.swift`: Microphone and Screen Recording reasons, a system-audio row with no status API. `ComputerPermissions.swift`: pane URL for system audio.
- Meetings subtab views, `StorageUsage` already has its category from TT1.

### TT4: polish

- Power profiles with thermal, low power and battery observers. Implemented.
- Scrubber context menu, Delete range, and `segments(in:)` bounded at both ends (migration `v3_segment_span`). Implemented.
- Permission-lapse banner and the status item states (paused, lapsed, recording a meeting).
- Data pane storage rows named for Time Travel and Meetings in `DataSettingsView.name(_:)`.
- Accessibility pass, localization of every new string.

## Phases

| Phase | Ships | Done when |
| --- | --- | --- |
| TT1 | Capture, privacy gate, redaction, storage, compaction, retention, the `timeline` tool's `search` and `frame` actions. No UI beyond Settings. | A real workday is captured. Tests pass. A search through chat and through `rick mcp serve` finds a thing seen that morning. Excluded and private windows produce gaps, no text. Disk per day is measured and written into this file. Retention removes a day and its files, and a kill during compaction loses no frame. |
| TT2 | Time Travel tab: Timeline, Search, Memory moved. | The tab order and shortcuts are right. Scrubbing a day stays responsive. Every state in the table renders. Memory works from its new home and from "Open Memory". History shows Chats and Tasks only. |
| TT3 | Meetings: detection, prompt, recording, transcripts, summary, actions. | A real call is detected, prompted, recorded on both channels and transcribed. A mid-call switch to AirPods keeps one meeting with two files. A missing system audio grant shows the fix-it and still records Me. Reminders and memory offers need approval. |
| TT4 | Profiles, lapse UI, status item, Data rows, polish. | Saver profile drops measured CPU against balanced. A revoked grant shows the banner and resumes on its own. |

```
 TT1 capture+store+tool --> TT2 tab UI --> TT3 meetings --> TT4 polish
   (no UI, usable by chat)   (scrub, search)  (audio, notes)   (power, lapse)
```

Tests: `RTimelineTests` use an in-memory pool and cover migrations, FTS triggers, fusion order, retention order and cascade, trigger debounce and floors, redaction cases, privacy filters and gap segments, compaction commit order, the meeting state machine, and device-switch rotation. Capture, OCR and audio sit behind small protocols so none of it needs a screen or a microphone.

## Open questions and risks

- **Screen Recording re-prompt.** macOS has re-asked for this grant on a monthly cadence in recent releases. Unverified for macOS 26 and 27. The lapse banner is the mitigation; confirm behavior on a real machine.
- **Process tap listeners.** Per-process `kAudioProcessPropertyIsRunningInput` listeners may not fire for every process. The 2 s poll is the fallback; measure its cost.
- **System audio grant.** No public status API. Detection is at record time, so the first seconds of a call can be lost on a fresh install.
- **Key events.** Typing-pause needs a global key monitor, which may need Input Monitoring. Unverified; the design works without it.
- **No diarization.** Two labels only. Several remote speakers all read as Them.
- **Speaker echo.** The Me channel carries call audio when the person uses speakers. The overlap filter is a heuristic.
- **`.m4a` fragments.** Unverified that `AVAssetWriter` fragments `.m4a`.
- **`timeline` frame over MCP.** Text only today. Image return needs MCP image content, which `rick mcp serve` does not send.
- **Disk.** No measurement yet. TT1 measures a real day before any retention default is defended.
- **NLEmbedding on screen text.** The sentence model suits prose; terminals and code embed poorly. Keyword search covers them. Quality is unmeasured.
- **OCR cost.** Vision on a full display is the heaviest step. The one-at-a-time rule and the hash skip bound it; TT1 measures it per profile.

Out of scope here: P2 delegate mode, P3 lume VM sandbox, P4 Siri gaps (in that order, after Time Travel), per-person diarization, auto-record, audio outside meetings, sync between Macs.
