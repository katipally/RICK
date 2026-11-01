# Rick audit (read-only), 2026-11-01

Scope: /Users/yashwanthreddy/Desktop/Project-RICK/RICK (Ref/ ignored). Nothing in the project was edited.
Legend: [V] verified in code or on disk, [I] inferred, [?] could not determine.
All paths below are relative to /Users/yashwanthreddy/Desktop/Project-RICK/RICK unless noted. "Kit" = Packages/RickKit/Sources.

```
        +-------------------------------+
        |  Notch SwiftUI app (macOS 27) |   App/  (7.3K LOC)
        +---------------+---------------+
                        | ChatStore.start (App/Chat/ChatStore.swift:139)
                        v
   ChatEngine -> FoundationChatModel -> Apple LanguageModelSession  (owns the tool loop)
                        |                    |
                        |            Apple SystemLanguageModel  OR  Gemma4 via MLX (Vendor fork)
                        v
   Tools: 12 native (RTools) + computer/type_text/computer_use/screen_context/delegate_task
          + read_skill + MCP (find/call/direct)           ALL gated by Approver
                        |
        AX API (invisible)   |   CUA Rust driver (background input, prebuilt 38MB binary)
```

## 0. Headline findings

1. [V] Rick is macOS-only. There is no iOS target, no phone link, no relay, no CloudKit, no Tailscale, no Bonjour, no Multipeer. project.yml has one platform (macOS 27.0), every SDKROOT in the pbxproj is macosx.
2. [V] Inference is 100% on-device: Apple `SystemLanguageModel` or Gemma 4 E2B/E4B (MLX, 4-bit). No cloud provider, no API key, no OpenAI/Anthropic/etc. code anywhere. The only outbound hosts in source are DuckDuckGo, Wikipedia, huggingface.co (model download). This is the real reason answers feel "generic": the brain is a 2B/4B model with an 8K (Apple) or 16K (Gemma) window.
3. [V] The "harness" is mostly Apple's FoundationModels `LanguageModelSession`. Rick does not run its own ReAct loop, planner, memory, or compaction beyond oldest-turn trimming. Rick adds guardrails (approvals, budgets, verification, failure recovery) around Apple's loop.
4. [V] Tools are generic and thin: 12 domain tools with an `action` arg (Calendar, Reminders, Contacts, files, shell, web, clipboard, notify, apps, shortcuts, mail, messages). Mail is send + latest-40 header list only; Messages is send-only; web search scrapes DuckDuckGo HTML.
5. [V] Computer use is the most developed and most differentiated area (about 7K LOC in RChat): AX engine that never moves the pointer, plus a visual fallback through a vendored third-party Rust driver (cua-driver 0.38.0) with background input, set-of-marks, verification receipts, checkpointed worker tasks.
6. [V] No file/device indexing, no @-mentions, no embeddings, no long-term memory. Only: Spotlight `mdfind` inside the `files` tool, and an FTS5 index over chat history.
7. [V] No generative UI. Replies render as Markdown (MarkdownUI) with word-fade pacing, collapsible Thinking, and tool-step rows.
8. [V] Zero TODO/FIXME/HACK in source. 522 Swift Testing tests in the package (all passed on 2026-11-01) plus 208 XCTest funcs in AppTests, but the real-model and real-desktop suites are opt-in and were skipped in the latest report. Real-world task success is not measured.
9. [V] Big unmeasured risk: on this machine `~/.rick/models` is empty, so the default model (Gemma 4 E2B) is not downloaded and Rick silently answers with Apple's model. No log or report shows Gemma tool calling or Gemma vision computer use passing.

## 1. Layout

Root: /Users/yashwanthreddy/Desktop/Project-RICK has `RICK/` and `Ref/`. The root is not a git repo; `RICK/.git` is (73 commits, 2026-10-27 to 2026-11-01, branch main, working tree clean [V]). Branch `wip/sessions-1-4-2026-10-30` points at the same commit as main (688dea1) so it is redundant [V].

| Path | What | Size |
|---|---|---|
| App/ | macOS app target: notch UI, chat store, voice, views | 7.3K LOC Swift (Views 4.5K, Notch 1.3K, Chat 0.8K, Voice 0.6K, Core 0.2K) |
| Packages/RickKit | SwiftPM package, 5 libraries (swift-tools 6.2, macOS 27) | Sources 11.8K, Tests 9.7K |
| ..RChat | agent core: model bridge, computer use, MCP, skills, approvals | 7.0K (Tests 4.6K) |
| ..RTools | the 12 native tools | 2.3K (Tests 2.3K) |
| ..RStore | GRDB/SQLite sessions, FTS5, attachments, JSONL history mirror | 1.4K (Tests 1.5K) |
| ..RModels | MLX model catalog, download, runtime, prompt cache budget | 0.85K (Tests 1.1K) |
| ..RHome | ~/.rick paths, settings, config file watcher, log | 0.26K |
| AppTests/ | XCTest app-hosted tests (pill state, voice, notch, attach card) | 2.7K |
| Vendor/mlx-swift-lm | Forked upstream MLX Swift LM, tracked in git (657 files) | about 167K LOC Swift; Rick change is prompt-cache reuse (RICK_FORK.md) |
| Vendor/CUADriver | Prebuilt `cua-driver` 0.38.0 Rust binary (38.7MB) + licenses; gitignored | binary only, source is not in this repo |
| scripts/ | build, signing, CUA prepare/embed, eval report, desktop fixture | 13 files |
| docs/ | computer-use-roadmap.md (129 lines), skills-and-mcp.md, history-mirror.md | |
| examples/skills | 2 sample SKILL.md | |
| build/ | only `build/evaluation/` logs and JSON from Oct 28 to Nov 1 (gitignored) | 588K |
| dist/ | EMPTY (gitignored). README says "Open dist/Rick.app", so no built app exists right now | |
| Rick.xcodeproj | generated by XcodeGen from project.yml (single target Rick + RickAppTests) | |

Build systems [V]: XcodeGen (project.yml) -> Xcode project; SwiftPM package for Kit; Cargo only to build the third-party CUA driver from `cua-main` (in Ref/, referenced by scripts/prepare-cua-driver.sh); shell scripts. Languages: Swift, a Python eval reporter (scripts/evaluation-report.py), zsh.

README.md is one 62KB file with extremely long single-paragraph bullets; it is accurate on most points (see section 12 for disagreements).

Stale or duplicate trees: none duplicated. Stale: `~/.rick/settings.json` carries keys `ask_hotkey`, `ask_hotkey_enabled`, `screen_context_enabled`, `voice_log_enabled` that no code reads, and `~/.rick/logs/rick.log` shows "Ask hotkey registered: Option+Space" from an earlier build. So an earlier, wider feature set was trimmed (commits "Remove dead code and outdated comments" 93601d5, 94ece50). `~/.rick/voice/` and `~/.rick/memory/` are empty dirs [V].

## 2. Platforms and Mac-to-phone

- macOS app: yes. LSUIElement menu bar + notch panel app, `@main RickApp` (App/RickApp.swift:8), status item titled "Rick" (RickApp.swift:41). Deployment target macOS 27.0 only (project.yml:6-8,22).
- iOS app: does not exist [V]. grep for UIKit/iPhone/iOS in App and Kit sources returns nothing. (The vendored mlx-swift-lm supports iOS, but Rick does not use that.)
- Mac-to-phone remote link: does not exist [V]. grep for CloudKit, Tailscale, MultipeerConnectivity, Bonjour, NWListener, WebSocket, relay: no hits outside Vendor/. Nothing listens on a network port. The only network client code is MCP http transport, web fetch/search, and HF downloads.
- Siri/Shortcuts/App Intents: none. project.yml:57 states "This app declares no AppIntents". Rick can RUN Shortcuts (`shortcuts` tool) but exposes nothing to them.

## 3. Agent harness

### 3.1 Flow (verified)
```
send() ChatStore.swift:108 -> start() :139
  persist user msg (SessionManager.beginUserTurn/append) :187-195
  core.activateModel() :203  -> ModelRuntime.activate (Apple or MLX, fallback to Apple if Gemma missing/OOM)
  build system prompt :225-236 (one line + custom instructions + skills + capability line + desktop guidance)
  build tools :240-254 (12 native, read_skill, MCP direct, find/call mcp, 5 computer tools)
  RecoveringTools.wrap :257  -> FoundationChatModel :257 -> ChatEngine.run :259-261
  for await AgentEvent -> Reply -> UI; checkpoint to DB every 1s or tool boundary :275-278
```
- Model call: `LanguageModelSession(model:tools:transcript:)` then `session.streamResponse(to:options:)` (Kit/RChat/FoundationChatModel.swift:154,161). Streaming = cumulative snapshots coalesced to about 20/s (ChatEngine.swift:38-39, SnapshotCoalescer :88).
- Tool-call loop: owned by Apple's framework. Rick has no loop counter of its own. [I] the framework's internal max rounds is unknown; Rick bounds tools instead: ToolGate 24 calls/turn (Kit/RTools/ToolGate.swift:9,35), computer budget 40 calls or 10 min (Kit/RChat/ComputerSafety.swift:74-75), MCP budget 16 ops, worker 12 calls/120s.
- Providers/models [V]: Apple on-device (ModelCatalog.apple), Gemma 4 E2B (default) and E4B 4-bit via MLX (Kit/RModels/ModelCatalog.swift:44-56). Qwen 3.5 was removed (test `removedQwenIdsFallBackToTheDefault`). Sampling temp 1.0, top-p 0.95 for Gemma (MLXBackend.swift:~69).
- Planning: none in the main chat. Only the visual agent has an explicit decide/verify loop (LocalDesktopAgent.swift, 40 decisions, ComputerPlanner.swift) and the worker has its own session.
- Sub-agents: `delegate_task` (Kit/RChat/OnDemandAgent.swift:14) runs one serial local worker (own context, 12 tool calls, 120 s, max 3 per turn, no recursion). Checkpoints in `~/.rick/data/tasks/` with attempt counts and a separate "completion reviewer" model call.
- Memory: none. README says memory graphs are excluded; `~/.rick/memory/` is reserved and empty. Only in-conversation transcript plus custom instructions.
- Cross-turn context: only reply TEXT (and images) is replayed. Tool calls and results are dropped from the next turn (FoundationChatModel.swift:381 `case .thinking, .tool, .failure: return nil`), so the model forgets what it found or did in earlier turns.
- Context management: token-count whole prompt (FoundationChatModel.swift:127); if over limit, `LocalTranscript.fitting` binary-searches the longest suffix of turns that fits (:287-314); reply budget capped at half the context, plus 2048 for reasoning models (:199-203). No summarisation or compaction; the oldest turns are simply dropped with a UI notice (.contextTrimmed). Context-overflow retry drops the oldest turn and retries only if no tool has started (:177-182). Tool results capped to 1/8 of the context (Kit/RChat/ResultBudget.swift).
- Prompt cache: custom MLX KV prefix reuse across turns (Vendor/mlx-swift-lm PromptCacheReuse.swift, RModels/PromptCacheBudget.swift). Gemma text-only; images or changed tools rebuild it.
- Retries/errors: no network retry layer (nothing to retry). Failed tool returns a short string to the model (RecoveringTool.swift:15-49, 3 consecutive failures pause the tool). Typed Apple errors mapped to user text (FoundationChatModel.swift:208-230). User Retry re-runs the last prompt (ChatStore.swift:380). Stop = task cancel + 5 s join (ChatStore.swift:287).
- Permissions/approvals: single gate `Approver` (Kit/RChat/Approval.swift:28-57), risk `.standard` (can be "Always allow" via settings.json `always_allow`) or `.high` (never remembered: shell, mail, messages, MCP, computer, dotfile/Library changes). Per-app consent plus destructive-word and secure-field rules for computer use (ComputerSafety.swift). Inline approval cards in the pill.
- Sessions: SQLite (GRDB) conversations as "segments"; a new segment starts after 30 min idle (SessionManager.swift:38-49, setting `session_gap_minutes`). History browser, FTS5 search, continue/rename/delete. Readable JSONL mirror in `~/.rick/history/` (write-only; README matches code).
- Background/scheduled tasks: none [V]. No timers, launch agents, BGTask, cron. The only "background" notion is background INPUT delivery in the CUA driver, and interrupted worker tasks that can be explicitly resumed.
- System prompt: one sentence plus guidance blocks (ChatStore.swift:225). No persona, no per-tool usage examples. The long computer guidance string is in DesktopWorkflows.swift:5-8.

### 3.2 Weak points that make it feel generic [V unless marked]
- Tools lose cross-turn memory (above), so "do the same for the other one" style follow-ups can't work.
- Apple model: 8K window, so Shortcuts, Mail, Messages and notify tools are REMOVED when Apple is the active model (RickTools.swift:35, ChatStore.swift:223,241). Default model is Gemma, but it is not on disk here, so Apple is what actually runs [V, `ls ~/.rick/models` empty].
- `DesktopRequestPolicy.requiresReadOnly` (Kit/RChat/DesktopRequestPolicy.swift:8-14) substring-matches the whole user message for phrases like "read only", "don't change", "do not edit". A hit sets `readOnlyDesktop`, and ChatStore.swift:240 then registers NO tools at all (no web, calendar, files, MCP). Example: "don't change my calendar, just search the web" loses web. Likely an over-broad false positive [V by reading code; not run].
- Real usage data (the user's own DB, `~/.rick/data/rick.sqlite`) [V]: 175 assistant messages: 155 complete, 15 error, 5 aborted. 138 on Apple, 33 on Gemma E2B, 4 on qwen3.5-4b (old). Error texts seen: "Failed to parse generated content" (x2), "rejected tool call (undeclared_tool)" (x1), tool-invoke exceptions from type_text, screen_context and delegate_task (x4+), "selected app has no visible window on this Space" (x3). Most tool-exception errors are dated 2026-10-29/30, before RecoveringTool landed (commit 63a2a2d, 2026-10-31), so they may be fixed [I].
- Tool usage in saved history (JSONL, count of steps): screen_context 16, apps 9, files 8, clipboard 5, shell 4, web 3, calendar 3, delegate_task 2, one each mail/messages/contacts/shortcuts/notify. So only light use; one saved delegated task ("list the names of running apps").

## 4. Tool inventory

All tools are FoundationModels `Tool` structs with `@Generable` args. Registered in ChatStore.swift:240-254. "Real" = full implementation with tests using fakes; no stubs found.

### 4.1 Native domain tools (Kit/RTools, built by RickTools.make, RickTools.swift:38)
| Tool | Actions | File | Status |
|---|---|---|---|
| calendar | list, search, create, update, delete (EventKit) | CalendarTools.swift:22 | Real. Writes ask. |
| reminders | list, search, create, update, delete | CalendarTools.swift:131 | Real. |
| contacts | search only | SmallTools.swift:69 | Real, read-only. |
| files | search (mdfind), list, read (text only), write, move, trash, reveal | FilesTool.swift:70 | Real. Home, /tmp, /Volumes only; secrets denylist. No PDF or binary read; 200KB write cap. |
| shell | run zsh command (30s default, 300 max) | ShellTool.swift:12 | Real. Always high-risk approval. Command capped 2000 chars/30 lines. |
| web | fetch (text), search (DuckDuckGo HTML, DDG Lite, Wikipedia) | WebTool.swift:17, WebSearch.swift | Real but fragile: scrapes HTML endpoints; bot checks skip provider 5+ min. No JS rendering. SSRF guard (WebGuard). |
| clipboard | read, write | SmallTools.swift:15 | Real. |
| notify | post notification | SmallTools.swift:49 | Real, no approval. |
| apps | list, open, quit, openURL | SmallTools.swift:94 | Real. |
| shortcuts | list, run (CLI /usr/bin/shortcuts) | SmallTools.swift:166 | Real; omitted on Apple model. |
| mail | send, inbox (latest 40 headers via AppleScript) | MailMessagesTools.swift:34 | Real but narrow: no body read, no search beyond 40, no reply. Omitted on Apple model. |
| messages | send only | MailMessagesTools.swift:114 | Real send-only, no read. Omitted on Apple model. |

### 4.2 Computer and screen (Kit/RChat)
| Tool | What | File | Status |
|---|---|---|---|
| computer | AX: apps, windows, find, inspect, selection, press, setValue, type, focus, scroll, menu, key, open, raise, close; per-action verify | ComputerUse.swift:31 (+ComputerPlanner, AccessibilityTree, ElementSearch) | Real, most-tested. Opt-in real-desktop tests skipped by default. |
| type_text | exactly-labeled single-line field insert | TextEntryTool.swift:12 | Real. |
| computer_use | visual fallback (screenshot + set-of-marks + OCR + planner + completion check) via CUA driver | ComputerTurn.swift:10, LocalDesktopAgent, DesktopTool, CUADesktopDriver | Real but depends on vendored binary and vision-capable model. `ModelDesktopDecider.path` is nil without image-capable model (LocalDesktopAgent.swift:39-42). Last recorded Apple-vision real test FAILED (see 10). |
| screen_context | one-shot window or display screenshot read by local vision | ScreenContext.swift:57 | Real (ScreenCaptureKit). |
| delegate_task | local worker agent with checkpoints | OnDemandAgent.swift:14 | Real; only one run recorded in user data. |
| verify_task, verify_browser | worker-only evidence readers | TaskVerification.swift:44, BrowserVerification.swift:15 | Real, worker-only. |
| browser | worker-only DOM tool: open (isolated profile), bind, inspect, click, navigate | BrowserTool.swift:15 | Real code; needs bundled CUA driver; only registered inside workers (ComputerTurn.swift:~85-92). |

### 4.3 Extensions
| Tool | What | File |
|---|---|---|
| read_skill | read a SKILL.md or reference | SkillLibrary.swift:209 |
| find_mcp_tools, call_mcp_tool | generic MCP bridge, high-risk single-use approval | MCPTools.swift:79,120 |
| mcp_<server>_<tool> | direct MCP tools with real arg fields, only when a skill declares `mcp:` and is invoked with `$skill` (max 8) | DirectMCPTool.swift, SkillMCP.swift |

Built-in skills (prompt text only, DesktopWorkflows.swift:10-24): enter-text, rewrite-on-screen, move-items. Examples in examples/skills: concise-writing, folder-notes.

Schema budget: README claims 12 tools about 1.7K tokens, all about 3K [claimed; not re-measured here].

## 5. Computer use

[V] Two layers:
1. Accessibility engine (`computer`): AXUIElement reads and actions. AX calls run on bounded threads with timeouts (ComputerBackend.swift:~215-265 `bounded`). Press, setValue, focus, scroll-bar paging, menu-by-path run with no pointer movement. Typing and key chords use `CGEvent.postToPid` (ComputerBackend.swift:~181-198), i.e. delivered to the target process, not the HID tap. It does not hijack the real cursor. Mutations require an expiring revocable lease (ComputerActionLease.swift) and re-verification after each action. `open` uses NSWorkspace with `activates = true` (ComputerBackend.swift:~160), so it can bring an app forward.
2. Visual fallback (`computer_use`): CUA driver (Rust, vendored binary, launched as direct child, allowlisted tools in EmbeddedCUADriver.swift:~100) via MCP stdio. Window-scoped screenshots and clicks with `delivery_mode: "background"`; refuses and aborts if driver reports foreground delivery (CUADesktopDriver.swift:~30-35). This is per-window control (pid + window_id + capture_id) and is designed not to move the user's real cursor or steal focus. Evidence: opt-in fixture acceptance `build/evaluation/background-fixture.json` (2026-10-29, status passed: text matched, pointer preserved, foreground preserved) [V, one disposable fixture only]. Caveats: cannot capture full display or menu bar in background (CUADesktopDriver.swift:~55); a window on another Space is treated as missing.
3. Screenshots: ScreenCaptureKit for `screen_context` (ScreenContext.swift:171); the CUA driver captures for the visual path. OCR on-device (DesktopOCR.swift), Set-of-Marks overlay (SetOfMarks.swift).
4. AppleScript: only used by mail/messages tools (osascript, MailMessagesTools.swift:7-18). Not used as a general app-control path.
5. Foreground CGEvent driver `MacDesktopDriver` + Rick's own cursor/Stop overlay `DesktopOverlay`: present but not wired into production (see 11).
6. Emergency stop: Control-Option-Escape (ComputerEmergencyStop.swift) plus Stop button and "mouse move ends automation" text in prompts.
7. Whether the CUA driver draws its own virtual agent cursor on screen: [?]. Its THIRD_PARTY_NOTICES mention a cursor-overlay crate, but Rick never calls a cursor-show tool except `move_cursor` (CUADesktopDriver.swift:148). Not verified.

Not done per docs (consistent with code): real multi-display/Spaces certification, broad app/task matrix, selected workspace roots, patch preview (docs/computer-use-roadmap.md).

## 6. Browser

- Parent chat: only the `web` tool (HTTP fetch to text, DuckDuckGo scraping). No JS, no cookies, no logged-in sessions, private-network blocked (WebTool.swift:80-127).
- Browser automation exists only inside delegated workers (`browser`, `verify_browser`): exact-binding DOM snapshot, click by ref, navigate to http(s). It does NOT support typing in DOM, JS, uploads, or attach to the user's existing profile. `open` starts an isolated temporary profile with no cookies (BrowserTool.swift:~63). Needs the embedded CUA driver. The user's real signed-in Chrome/Safari can only be driven through generic AX or visual control. No Safari/Chrome AppleScript JS, no extension, no CDP use [V, driver env scrubs CDP, EmbeddedCUADriver.swift:~104-112].
- No browser tool in the parent chat; the model must call `delegate_task` to get one [V].

## 7. Installed-app connections

| Mechanism | State |
|---|---|
| MCP | Real. stdio and Streamable HTTP/SSE (MCPConnection.swift:19,241-260), config `~/.rick/mcp.json` in Claude Desktop shape, hot reload, per-call approval, schema validation, 15 s connect. User's mcp.json is empty. |
| Skills (SKILL.md) | Real. Import folder, `$name` invocation, `mcp:` deps. Text only; scripts not executed. User has none installed. |
| AppleScript | Mail and Messages only (osascript with args as data). |
| Shortcuts | Run/list via CLI. Not exposed to Shortcuts or Siri. |
| App Intents | none. |
| CLI | `shell` tool (zsh, approval every time). No curated CLI adapters. |
| EventKit/Contacts | direct frameworks. |
| Other apps (Notes, Safari, Finder, etc.) | Only through generic AX/visual computer use. No per-app adapters. |

## 8. Indexing and @-mentions

- File/device indexing: none. `files.search` shells to Spotlight `mdfind` (FilesTool.swift:193-214), name match first then content, drops Library and dotfolders, newest first among first 400 hits.
- Embeddings/vector search/knowledge base: none (grep negative).
- Chat history search: FTS5 over messages (Kit/RStore/MessageSearch.swift), triggers keep it in sync, surfaced in History view.
- Attachments: images (up to 20MB) and UTF-8 text files (up to 200KB) through the `+` glass attach sheet and drag/drop (App/Views/AttachCard.swift, App/Chat/AttachmentLoader.swift). Text files are inlined into the prompt (ChatStore.swift:115). No PDF or docs.
- @-mentions of files/apps/people: none. The only mention-like syntax is `$skill-name` at message start (RickSkill.invocation).

## 9. UI

- Stack: SwiftUI + AppKit panels. Notch window manager handles multiple displays, notch-less Macs, fullscreen handle (App/Notch/*). MarkdownUI 2.4 for replies with custom theme (App/Views/MarkdownTheme.swift, WordFade.swift, SettledPrefix.swift).
- Rich rendering: Markdown only. Reply = ordered text and tool-step parts (Kit/RChat/Reply.swift). Collapsible "Thinking" for reasoning models. Tool steps visible and saved. No charts, cards, forms, or model-driven UI components; "externally hosted Markdown images can still be loaded by the renderer" (README) is a privacy edge.
- Voice: input only. Hold Option (or Right Option/Control/Fn) to dictate with Apple `SpeechAnalyzer`; FFT bar visualiser (App/Voice/*). No TTS (grep for speech synthesis: none).
- Menu bar: status item with Open/Settings/Quit and a "Rick Tools" menu (Check Computer Access). Settings tabs: General, Models, Voice, Permissions, Extensions, Agent tasks, About.
- Overlay: the notch pill is the status/approval surface. A summon hotkey (Option+Space) existed in an earlier build but is not in code now.
- Siri/Shortcuts/App Intents: none.
- UI polish is the heaviest-invested area: roughly 4.5K LOC of Views, about 1K+ words of README on motion/timing, 2.7K LOC of app tests, a streaming benchmark test.

## 10. Reliability

Counts [V]: TODO 0, FIXME 0, HACK 0. `fatalError` 0 in source (7 in tests). `try!` 1 (MCPConnection.swift:286, a literal regex, safe). `@unchecked Sendable` 9 in source. `nonisolated(unsafe)` 0 (one `nonisolated(unsafe)` NSCache in FoundationChatModel.swift:346 matches differently, treat as 1).

Tests [V]:
- Package: 522 `@Test` (RChat 248, RTools 139, RStore 68, RModels 53, RHome 14 in the 2026-11-01 report, build/evaluation/report.json); all passed, 13 s.
- AppTests: 208 XCTest funcs (pill state, voice controller, push-to-talk, notch auto-open, attach card, settled prefix, word pacer, working status, chat session, driver host identity, streaming bench). Not part of the report.json counts.
- Coverage is deep on safety and plumbing with fakes: AX tree, ranking, ref re-resolution, approvals, destructive rules, budgets, history mirror, migration, web provider chain, model selection, download resume and checksums.
- Skipped by default (env-gated, not disabled with `.disabled`): real MLX model suites, prompt-cache suites, real Apple model suites, EventKit/Contacts integration, desktop fixtures. So the latest report says `real_local_inference: not_run`, `live_background_app_tasks: not_run`.
- Older local-model run (build/evaluation/local-model-report.json, 2026-10-29): exit_code 1, `realAppleDesktopDecisionSeesScreenshot` FAILED (local-model-tests.log:986). No `MODEL_BENCHMARK` or `PROMPT_CACHE` lines exist in the retained logs, so Gemma has no recorded real-model evidence here [V grep]. The roadmap itself states Gemma's single-call vision path "has only been exercised against fakes".
- Background fixture (2026-10-29): passed, single disposable app.

Logic risks and inconsistencies:
1. Over-broad read-only trigger removes all tools (3.2, DesktopRequestPolicy.swift:8; ChatStore.swift:142,240).
2. Model identity flips silently: default Gemma not on disk => Apple used (CanChat true via Apple). Different model means different tool set (Apple loses 4 tools) and different vision path, so answers differ run to run depending on download/memory state (ModelRuntime fallback, README "falls back"). [V]
3. Cross-turn tool amnesia (3.1).
4. Apple window 8K with about 2.6K tool schema tokens plus system prompt, long desktop guidance, and a 512-token default reply budget (`local_reply_tokens` 512, max 2048). Long tasks will hit trimming or `contextExhaustedMidTask` ("task used up the model's context after some steps had run"). [I]
5. Web search depends on scraping DDG HTML; any layout change returns "every provider failed". Tests use fixtures only (RToolsTests/WebFixtures.swift).
6. Stale tooling comments: two Qwen references remain (MLXBackend.swift:56, SetOfMarks.swift:99) though Qwen is gone.
7. `ToolGate.callLimit` (24) is shared by all native tools in a turn but computer, MCP and workers have their own separate counters, so there is no single turn-level budget. [V]
8. Silent rewrites: `ChatStore.start()` is a ~180-line closure mixing prompt building, tool assembly, model run, persistence (ChatStore.swift:139-319). Hard to test; AppTests/ChatSessionTests.swift covers only part of it. [I]
9. Per-turn rebuild of all tools and the CUA driver verification copy to `/private/tmp` (`rick-cua-bin-<uuid>`, EmbeddedCUADriver.swift:~55) cleaned only by `atexit`; a crash leaves 38MB dirs in /private/tmp. [I]
10. Approval UX: `.high` risk covers almost every computer action, so a multi-step computer task prompts repeatedly. [I]

## 11. Delete candidates (evidence; ask before deleting)

| Candidate | Evidence | Size |
|---|---|---|
| Kit/RChat/MacDesktopDriver.swift (foreground CGEvent visual driver) | Only referenced by `DesktopSession` convenience init (DesktopTool.swift:164-165, no caller; production uses `CUADesktopDriver` directly, ComputerTurn.swift:166), ComputerBackend.swift:183,193 (uses its `eventTag` constant only), and one test (DesktopTests.swift:388 plus opt-in `realMacDesktopInputAndCapture`). README says foreground driver is "only for explicit native fixture tests". `ComputerTurn.driverClient()` already refuses without CUA, so the fallback can never run. | 401 LOC |
| Kit/RChat/DesktopOverlay.swift (Rick cursor + Stop panel) | Only instantiated by MacDesktopDriver (MacDesktopDriver.swift:65). | 164 LOC |
| DesktopSession convenience init with MacDesktopDriver fallback | no callers (grep `DesktopSession(consent`) | about 6 lines |
| scripts/desktop-fixture.swift, prepare-desktop-fixture.sh and opt-in `RICK_RUN_DESKTOP_TESTS` / `RICK_RUN_COMPUTER_TESTS` / `RICK_RUN_AGENT_DESKTOP_TESTS` tests | exercise the foreground driver and AX against a fixture; keep only if AX fixture tests stay valuable | |
| Vendor/mlx-swift-lm full fork tracked in git | 657 files / about 167K LOC vendored with its own Tests, IntegrationTesting, skills, tools, CLAUDE.md, AGENTS.md, CONTRIBUTING; Rick changes 3 files (RICK_FORK.md). Candidate: reduce to a patch or a pinned fork dependency | 46MB |
| `wip/sessions-1-4-2026-10-30` branch | identical to main (688dea1) | |
| Stale settings keys in `~/.rick/settings.json` (ask_hotkey, ask_hotkey_enabled, screen_context_enabled, voice_log_enabled) | no code reads them; preserved as unknown keys | user data, not repo |
| `Config/Signing.local.xcconfig`, `build/evaluation/*` | local artifacts, gitignored (Signing.local) | |
| Roadmap session-log sections in docs/computer-use-roadmap.md (Oct 28-29 hardening narrative) | reads as changelog rather than documentation; global rules say not to document history | docs |
| `dist/`, `build/` | empty / logs only | |
| `Ref/` | out of scope (audited separately) | |

Not recommended to delete: RChat verification stack (TaskVerification, BrowserVerification, ComputerActionLease, ComputerOwnership) is heavily tested but is large relative to demonstrated usage (one saved delegated task); mark as "improve or simplify", not dead.

Orphan check [V]: a scan of every top-level type in App and Kit/Sources found no type referenced only once (other than `RickApp`, the entry point). So there is no dead type, only the dead-by-wiring items above.

## 12. Docs vs code disagreements

1. User framing "AI agent for macOS and iOS": code and README are macOS-only (README line 3 "native macOS 27+ notch chat app").
2. README line 7 "Open dist/Rick.app": dist/ is empty. Needs `scripts/build.sh` and the CUA driver prepared from `Ref/cua-main` first (clean checkout cannot build without it, README:166).
3. docs/computer-use-roadmap.md manual script step 3 mentions "Rick cursor, Stop panel, numbered marks" for `computer_use`. The Rick cursor and Stop panel are only in the unwired foreground driver. Stop in chat and Control-Option-Escape still exist.
4. README says "Rick uses ... Settings: seven tabs" (matches SettingsView) and "twelve built-in tools" (matches RickTools.make), "memory reserved" (matches empty dir), "no TTS" implied (matches).
5. README claims real on-device chat, vision and tool tests were done in the running app (README:240); retained evidence shows the last real-local-model run failed and the default report marks real inference `not_run`.
6. README model section claims Gemma is the default and "Rick therefore works on a cold start and offline" via Apple fallback: true, but means default users on 8K Apple get 4 fewer tools, which README states in one sentence (README:146).
7. README says Apple's `SystemLanguageModel` and Gemma, "no hosted model": verified true.

## 13. Not fully covered

- Did not read every View file (HomeView 706, SettingsView 511, NotchComposer 524 etc.) line by line; UI conclusions come from file structure, README, and greps.
- Did not read SessionManager, HistoryMirror, RickMigration, ModelLibrary/HuggingFaceTransport in depth; conclusions on persistence rely on README plus headers, plus live inspection of `~/.rick/data/rick.sqlite` and history JSONL.
- Did not read AccessibilityTree/ElementSearch/ComputerPlanner internals line by line, nor the whole CUA driver protocol surface (binary not inspected, source in Ref/).
- Did not run any test, build, or the app (as instructed), so the pass/fail facts come from retained logs in build/evaluation/ and may be stale against the current source (report.json source_sha256 not recomputed).
- Did not inspect vendored mlx-swift-lm beyond RICK_FORK.md.
- Whether Gemma 4 E2B actually handles Rick's 5+ tools and long guidance reliably is unknown; no retained benchmark.
