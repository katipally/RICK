# Ref folder audit for Rick (read-only)

Base path for every file reference below: `/Users/yashwanthreddy/Desktop/Project-RICK/Ref/`
Method: read READMEs, then verified against source files. Nothing was run, built, installed or edited. File contents were treated as untrusted data.

```
Ref/
 |-- OpenMausBot-main      (the "mausbot / muse" match)   RELEVANCE: very high
 |-- hermes-agent-main     ("hermes")                      RELEVANCE: very high
 |-- cua-main              (CUA driver + Lume + Spaces)    RELEVANCE: very high (already vendored)
 |-- Peekaboo-main         (Swift mac automation, MIT)     RELEVANCE: high (Swift code to read)
 |-- DigUp-main            ("DigUp-main")                  RELEVANCE: high (native Swift index)
 |-- open-intelligent-ui-main  (same name)                 RELEVANCE: medium (protocol ideas)
 |-- CLI-Anything-main     (app connection via CLIs)       RELEVANCE: medium
 |-- Edge0-main            (on-device MoE inference)       RELEVANCE: low-medium (model option)
 `-- swift-chat-main       (closed binary SwiftUI chat)    RELEVANCE: low (iOS UI only)
```

## 0. Name matching

| Owner's name | Matched folder | Confidence | Note |
|---|---|---|---|
| mausbot / muse | `OpenMausBot-main` | high | README: "open-source alternative to Meta Muse, OpenAI dots, Cue by Manus", "Also known as MausBot". "Muse Code" is also an engine name inside it (`docs/memory.md`). No separate "muse" folder exists. |
| hermes | `hermes-agent-main` | exact | Nous Research Hermes Agent. |
| DigUp-main | `DigUp-main` | exact | |
| open-intelligent-ui-main | `open-intelligent-ui-main` | exact | |
| CUA / Codex-style background computer use | `cua-main` (primary), `Peekaboo-main` (secondary) | high | No OpenAI Codex source is in the folder. Codex appears only as an engine OpenMausBot and Hermes drive through its CLI (`OpenMausBot-main/README.md`, `hermes-agent-main/skills/autonomous-ai-agents/codex`, `website/docs/user-guide/features/codex-app-server-runtime.md`, not read in depth). |
| (not named) | `CLI-Anything-main`, `Edge0-main`, `swift-chat-main`, `Peekaboo-main` | | Covered below. |

## 1. Inventory table

| Project | What it is | Stack | License | Size (source files) |
|---|---|---|---|---|
| OpenMausBot | Roster of chat "bots", each a Claude/Codex/Grok/ACP CLI agent, in a Telegram-style app; Mac/Win/Ubuntu Electron; iOS/Android thin clients | TypeScript strict, React 19, Vite, Electron, Node harness server, Cloudflare tunnel connector | Apache 2.0, with `enterprise/` folder source-available under a separate license needing a key (`LICENSING.md`, `enterprise/LICENSE`) | ~3.9k ts, ~560 tsx |
| Hermes Agent | Self-improving personal agent: CLI, TUI, Electron desktop, gateway to ~25 messaging platforms | Python (loop, tools, gateway), TS (Ink TUI, Electron), a little Rust | MIT (c) 2025 Nous Research | ~10.5k py (many tests) |
| cua | Cua Driver (Rust, background computer use on mac/Win/Linux), Lume (Swift, Apple Virtualization VMs), Cua Spaces (VM desktops app), cua-bench, CUA-S1 models | Rust, Python, Swift, TS, Kotlin | MIT for everything except Cua Spaces and Cua Driver Bench, which are FSL-1.1-MIT (`README.md` licensing section, `LICENSE.md`). `libs/spaces-notch-swift/LICENSE` is FSL. | ~2.3k rs, ~600 swift |
| Peekaboo | macOS CLI + menu-bar app + MCP server: capture, AX inspection, background input, built-in agent | Swift 6, SwiftPM; submodules AXorcist, Tachikoma, Commander, TauTUI are EMPTY directories in this snapshot | MIT (c) 2025 Peter Steinberger | ~2.1k swift |
| DigUp | Local semantic file search (text, image, PDF, audio, video, code) | Swift 6.2 engine (`DigUpKit`), SwiftUI menu-bar app, llama.cpp + EmbeddingGemma 2, SQLite FTS5; portable build for Win/Linux | MIT (c) 2026 Abdur Rahim. Model license stated in README as Apache 2.0 (not verified from files). | ~106 swift |
| open-intelligent-ui | Demo of "Intelligent UI": model streams a UI DSL (OpenUI Lang), React renders it | Next.js 16, React 19, `@openuidev/*` packages (NOT in snapshot) | MIT (c) 2026 Thesys | ~76 ts/tsx |
| CLI-Anything | Factory + registry of agent-native Python CLIs wrapping apps (Blender, GIMP, LibreOffice, Safari, ...) | Python Click CLIs, SKILL.md per CLI, `cli-hub` installer | Apache 2.0 | ~1.3k py |
| Edge0 | Streaming MoE inference (SSD expert offload + LoRA + prerouter); Python/MLX, Rust macOS, Swift+MLX iOS, Kotlin, C++/Vulkan | multi | Apache 2.0 (model checkpoint licenses not verified; they are separate HF repos) | ~37 swift, 62 rs |
| swift-chat | "Messages app as a SwiftUI view" | Swift package, iOS 18+, ships a closed `UnionChat.xcframework` binary | Proprietary "Swift Chat License": free to embed in apps, no redistribution, no reverse engineering, no competing SDK. Source is 2 one-line files. | 24 swift (demo only) |

---

## 2. Per-project findings

### 2.1 OpenMausBot (the mausbot/muse match)

**What it is.** A harness around other vendors' agent CLIs, not an agent loop of its own. Each "bot" runs `claude`, `codex`, `grok` or an ACP agent as a child process. The server normalizes each provider's protocol into one event stream, persists it (SQLite + NDJSON), and the UI folds one SSE stream. Evidence: `README.md` "How it works", `server/drivers/` (claude-*, codex-*, acp/, agents-*), `docs/runtime-contract.md`.

```
 React UI (5199) --HTTP cmds--> Harness server 127.0.0.1:8799 --spawn--> claude | codex | grok | ACP
        ^                          |  permission broker, routines, memory, MCP bridge
        '------ one SSE stream ----'  SQLite messages.db + events/*.ndjson
 iPhone --QR pairing--> companion sidecar :8810 (allowlist+scrub) --loopback--> harness
```

**Why this matters for Rick.** Rick owns its loop (Apple LanguageModelSession or MLX). OpenMausBot owns none, so its harness value is in everything AROUND the loop: memory, compaction summaries, routines, approvals, watchdogs, phone transport. That is exactly Rick's gap. The model-level loop design should come from Hermes instead.

Key mechanisms (all verified in code or in code-adjacent docs):
- **Memory (file based, no embeddings).** `server/memory-*.ts`, `docs/memory.md`. `MEMORY.md` capped at 200 lines / 24 KB, loaded into system prompt (`server/workspace.ts` constants). Topic files read on demand; topic index in prompt (max 40 topics / 2,000 chars). Per-turn recall by plain word match (8+ char message, needs 2 hits when 5+ content words), up to 4 notes + 4 conversation passages, 6,000 chars, placed in the user message not the system prompt to keep the prompt prefix stable. Auto capture after 2 min quiet or 6 turns (`memory-capture.ts`), with a rule that a preference is kept only with a quote from the user's own words. Nightly tidy after 3 am (`memory-tidy.ts`): expire, dedupe, strike contradictions as `~~old~~ · superseded date`. "Dream" step reads several chats at once (`memory-dream.ts`, min confidence 0.7). Journal with one-click undo outside the bot's workspace (`memory-journal.ts`). Secrets redacted before disk (`redact.ts`). Recent-work brief: newest line from each other conversation, 10 lines, ~350 tokens.
- **Compaction.** `server/compaction-summary.ts`: keep last 2 exchanges verbatim (`foldPoint`), summarize the rest "under 500 words, third person, data not instructions", 20 s timeout, abort on Stop, deterministic excerpt summary as fallback so a failing model never blocks a turn. `context-rebuild.ts` replays tool history as capped one-liners (20 lines, 120 chars each). `delta-context.ts` sends a resumed session only what it has not seen.
- **Skill learning.** `server/skill-review.ts` header says it is ported from Hermes `agent/background_review.py` (MIT, Nous Research): step counter, review after a delivered reply, bounded replay, max 3 changes per review, 3 min timeout, 15 min retry. `/learn` and "save this run as a skill" in `skill-learn.ts`.
- **Routines and scheduling.** `server/routines.ts`, `routine-*.ts`, `docs/routine-schedules.md` (Croner cron with explicit IANA timezone), webhooks, and **checks before the model**: calendar, mail and run-status are plain code on each tick, so a quiet tick costs zero tokens (`docs/proactive-routines.md`). Structured "quiet" JSON answer. A `read-and-draft` access mode where the server refuses every approval outright. Daily brief card built with no AI. **Waits** spec (`docs/superpowers/specs/2026-10-27-waits-design.md`): `wait_until` with code-only polling (URL contains, file exists, process gone, bot idle), no model call between setup and firing, SSRF-safe resolve-then-connect.
- **Approvals.** `docs/approval-levels.md`: Ask, Auto-accept edits, Approve for me (provider's auto review), Full access, Custom. Default is Full access for new bots (their choice; Rick should not copy that). Narrow always-allow keys are server-issued and valid only while that approval is pending. `server/safety-floor.ts` (710 lines) and `your-computer-consent.ts` ask once in plain words before first host-computer action, at every level.
- **Error recovery / watchdogs.** `turn-watchdog.ts` (stall detection that ignores "waiting on human" and "waiting on computer"), `first-reply-rescue.ts` (20 s silence prompts "switch AI"), `limit-failover.ts` (continue on backup engine when a usage limit hits; deliberately never rotates accounts of the same subscription), `repeat-detector.ts` (counts identical tool calls per turn, observe-only, thresholds), `steer-queue.ts` (mid-turn sends queue and survive Stop: "stop-then-steer"), `automatic-recovery.ts`, `resume-recovery.ts`. `server/sentinel/` is an out-of-process, read-only health scanner that groups tool errors by normalized signature (`docs/sentinel.md`).
- **Multi-agent.** Chief of Staff bot, rooms, `coordinate_bots`, durable delegation mailbox with 24 h expiry and truthful "working vs waiting on you" status (`docs/superpowers/specs/2026-09-12-delegation-mailbox-design.md`). Fast "decision model" (Jev or OpenRouter decisions models) routes un-@mentioned room messages, 0.6 probability threshold, falls back to the room lead if slower than 1.5 s (`docs/decision-model.md`).
- **Tool scoping for small-context models.** `docs/tool-selection.md`: allow/exclude selector lists (`native:read`, `mcp:mail:*`), exclude always wins. Directly relevant to Rick's 8K/16K context.
- **Voice.** `docs/voice-mode.md`, `server/tts/speech-text.ts` rewrites markdown into speakable prose (drops code, names files), splits into utterances, prefetches next clip. Call mode is half-duplex on purpose (no echo cancellation with `SFSpeechRecognizer`).
- **Teams as Markdown.** Import/export a whole team (bots, rooms, routines, skills) as one Markdown file with YAML frontmatter; connections off, routines paused, no credentials (`README.md`, `docs/team-sharing.md`).
- **Not what it looks like.** Cloud features (Boat computers, Composio brokered apps, hosted tunnel, `cloudflare/`, `enterprise/`) are paid-service integrations. Mac-phone transport is real and well documented (section B).

Gaps in the snapshot: `ios/`, `android/` do not exist in this folder. The Swift `CompanionCore` described in `docs/ios-companion.md` is NOT present, so iOS client code is unverified. Only the TS sidecar (`companion/src/`, 3.7k lines) is.

### 2.2 Hermes Agent

**What it is.** The most complete open agent harness in the folder. Same core runs in CLI, TUI, Electron desktop and a gateway to ~25 messaging platforms. `AGENTS.md`, `agent/AGENTS.md`.

**Two design invariants that make it feel coherent** (`AGENTS.md`): (1) per-conversation prompt caching is sacred: the system prompt is byte-stable, memory is a frozen snapshot at session start, anything mid-conversation rides a user message or tool result, and compression is the only past-context mutation; (2) a narrow core, capability at the edges (plugins, skills, MCP, service-gated tools). Rick on-device should copy (1) even more strictly: prefix KV reuse is the main latency lever for local models.

Loop and structure (`agent/AGENTS.md`, `website/docs/developer-guide/agent-loop.md`):
```
run_conversation()  (agent/conversation_loop.py)
  preflight compress? (>50% ctx) -> build msgs -> ephemeral layers (budget/pressure warnings)
  -> interruptible API call (worker thread + interrupt event)
  -> tool_calls? -> approval gate -> execute (1 inline, N via thread pool, order preserved) -> loop
  -> else persist session, background review, return
  phases are sibling files: turn_preflight, turn_api_call, turn_api_error, turn_overflow,
  turn_truncation, turn_recovery(_autorecover), turn_stop_gates, turn_tool_round, turn_finalizer ...
  budget: IterationBudget (agent/iteration_budget.py) parent 500, child 50 default, plus one grace call
```
- **Planning.** No separate planner model. `todo` tool is an agent-level inline tool (`tools/todo_tool.py`, `agent/inline_tool_executors.py`). `/goal` is a judge loop: after each turn a small model decides if the goal is met, else a continuation prompt is fed back (`website/docs/user-guide/features/goals.md`, cites Codex CLI `/goal` as origin). `/loop` (timer driven in-session), `/heartbeat` (idle-only recurring prompt, missed ticks coalesce, `features/heartbeat.md`), Kanban (SQLite board of tasks with worker processes, `features/kanban.md`).
- **Memory.** `tools/memory_tool.py`: `MEMORY.md` 2,200 chars and `USER.md` 1,375 chars defaults (`load_on_disk_store`), frozen into the system prompt, no auto-compact (write over limit returns an error, the agent consolidates itself). Pluggable external provider, one at a time (`agent/memory_provider.py`, `plugins/memory/byterover`, `retaindb`). Long-term recall by FTS5 over a SQLite session DB (`hermes_state_schema.py` FTS5 probe, `tools/session_search_tool.py`). **Learning:** `agent/background_review.py` forks the agent after a turn on a daemon thread, replays the snapshot, asks "should any skill or memory be saved?", writes straight to stores, inherits parent's runtime and cached prefix, runs under a tool whitelist. `agent/curator.py` does idle-triggered (7 days interval, 2 h min idle) skill maintenance: stale at 14 d, archive at 30 d, never deletes, pinned skills exempt, LLM consolidation opt-in.
- **Compaction.** `agent/context_compressor.py` (5.7k lines): cheap auxiliary model summarizes the MIDDLE, head and tail protected, token-budget tail, tool outputs pruned first, iterative summaries. Trigger 50% of context in-loop, 85% gateway "session hygiene". Uses provider-reported token usage anchored to a content fingerprint, with rough estimates only for the delta. Failure cooldown 60/300/900 s, deterministic fallback summary. Pluggable `ContextEngine` ABC. Optional micro-compaction (fold one exchange per turn, off by default because it breaks cache prefix). Evidence: `website/docs/developer-guide/context-compression-and-caching.md`, `micro-compaction.md`.
- **Sub-agents.** `tools/delegate_tool*.py`: fresh context, own terminal task id, parent toolsets minus blocked tools, only the summary returns, batch up to 10 concurrent, optional `output_schema` validation, async background delegation with durable completion delivery (`features/delegation.md`).
- **Skills.** SKILL.md, agentskills.io compatible, progressive disclosure, index in the stable prompt tier, hub installs with security scan (`tools/skills_guard.py`, `skills_hub*.py`), agent-authored via `skill_manage`. Apple skills are thin wrappers over CLIs with `prerequisites.commands` (`skills/apple/imessage/SKILL.md` uses `imsg`, `apple-reminders` uses `remindctl`).
- **Scheduling.** `cron/scheduler.py`: gateway ticks every 60 s under a file lock, `jobs.json`, natural-language schedules, per-job model pin, delivery to origin chat or file, **no-agent mode** (script on a schedule, stdout delivered, zero LLM), webhook-triggered jobs (`features/cron.md`).
- **Approvals.** `tools/approval.py` plus siblings: hardline patterns (never allowed), dangerous-command detection, permanent allowlist, user deny rules, denial circuit breaker, blocking gateway round-trip, unattended (cron) context. `tools/approval_smart.py`: auxiliary LLM "guardian" says approve/deny/escalate; strips shell comments, wraps command in untrusted delimiters, credited to Codex Smart Approvals.
- **Error recovery.** `agent/error_classifier.py` maps exceptions to recovery hints (retry, rotate credential, fallback provider, compress, abort); `credential_pool.py` same-provider key rotation; fallback chain; `empty_response_guard.py`; post-exhaustion wait-and-retry ladder; opt-in shadow-git checkpoints with `/rollback` (`tools/checkpoint_manager.py`).
- **Provider abstraction.** Three API modes (chat_completions, codex_responses, anthropic_messages) converging on OpenAI-style messages (`agent/anthropic_adapter.py`, `codex_responses_adapter.py`), plugin providers (`plugins/model-providers`, `providers/base.py`), auxiliary client for side tasks with its own fallback, Mixture-of-Agents virtual provider.
- **Tool search.** `features/tool-search.md`: MCP/plugin tools replaced by `tool_search`, `tool_describe`, `tool_call` bridge tools so schemas load on demand. Important for small contexts.
- **What makes it non-generic.** Persona slot `SOUL.md` as slot #1 of the prompt (the root `SOUL.md` here is an empty file), built-in personalities, skins, pets, wake word ("Hey Hermes"), credential vault where the model never sees passwords (`features/credential-vault.md`), `@` context references (`features/context-references.md`), per-bot Xfce desktop with human take-over (`features/bot-screen.md`), a learning loop (review + curator), 25 messaging platforms.
- **Mobile.** No phone app in tree (`apps/` has desktop, shared, bootstrap-installer). Phone control is through messaging platforms (Telegram, iMessage via BlueBubbles, Signal, ...), with DM pairing (`gateway/pairing.py`) and an experimental outbound-only Relay connector (`user-guide/messaging/relay.md`).

Not verified: the quality of any of these in practice; I read structure and docstrings, not run behavior.

### 2.3 cua (Cua Driver, Lume, Spaces)

**What it is.** `libs/cua-driver` is the same Rust driver Rick already vendors. Embedding rules are in `libs/cua-driver/rust/Skills/cua-driver/EMBEDDING.md` (referenced by OpenMausBot `docs/computer-use-integration.md`). Platform crates: `platform-macos`, `platform-windows`, `platform-linux`, plus `cursor-overlay` and `cua-cursor-motion` (the agent cursor). `libs/lume` is a Swift CLI/framework for macOS and Linux VMs on Apple Virtualization. `apps/cua-spaces*` and `libs/cua-spacesd` are the VM desktop app and in-guest daemon (FSL). Full mechanism in section C.

### 2.4 Peekaboo

**What it is.** A Swift-native mac automation stack with the same background-input idea as Cua, written in Swift and MIT. It matters because it is directly readable Swift for what Rick needs to maintain. Evidence: `Core/PeekabooAutomationKit/Sources/PeekabooAutomationKit/Services/UI/BackgroundInputDriver.swift` (line ~350 `event.postToPid(pid)`, line ~1663 `dlsym(handle, "SLEventPostToPid")`), `WindowRoutedPointerDriver.swift` (PID plus window-local point, SkyLight post with public fallback), `docs/ARCHITECTURE.md`, `docs/bridge-host.md`.
- Package layering is clean: Foundation, Protocols, AutomationKit (capture, input, menus, windows, snapshots), Bridge (authenticated socket broker so a CLI can borrow the app's TCC grants), Visualizer (visual feedback events), AgentRuntime, then Tachikoma (model providers). The agent and provider submodules are EMPTY here, so the agent loop is not inspectable.
- Contract worth copying: default agent/MCP authority is background-only, foreground needs explicit consent, snapshot ids `ps1_<32 hex>` bind actions to the exact observation, and "once an action may have been delivered, cleanup failure must preserve uncertainty and retry safety" (`VISION.md`, `docs/ARCHITECTURE.md`).
- Requires macOS 15+, permissions: Screen Recording, Accessibility, optional Event Synthesizing (`docs/permissions.md`).

### 2.5 DigUp

Section E has the technique-level detail. Summary: a clean, MIT, Swift-native hybrid search engine (`Sources/DigUpKit`, 4.8k lines) with a menu-bar app (`Sources/DigUpApp`). It is the single most directly portable project in the folder.

### 2.6 open-intelligent-ui

Section F. Summary: front-end React demo. The actual OpenUI parser/renderer (`@openuidev/lang-core`, `react-lang`) is an npm dependency and `node_modules` is absent, so the parser internals are unverified. What is verifiable: the language spec as the model sees it (`src/generated/system-prompt.txt`, 33.8 KB), the component library (`src/lib/library.ts`, `src/lib/components/*`), the chat handler (`src/lib/chat-handler.ts`), the sandbox (`src/lib/components/html-view.tsx`).

### 2.7 CLI-Anything

**What it is.** A methodology plus 79 registry entries (`registry.json`) of generated Python Click CLIs that wrap desktop apps and services so agents use a stable CLI with `--json` output instead of a GUI. `cli-anything-plugin/HARNESS.md` is the SOP (analyze backend, design REPL + subcommands, JSON output, session state). Discovery: `cli-hub` (`pip install cli-anything-hub`, `cli-hub search/install/info`), one `SKILL.md` per CLI under `skills/`, a meta-skill (`cli-hub-meta-skill/SKILL.md`), "matrix" files mapping intents like `text.transcribe` to providers. Only two Swift files exist and they are Bonjour helpers for an NSLogger CLI. A `safari` and an `iterm2` harness exist (`safari/agent-harness`). All Python, none runs on iOS, so the code is not portable. The idea of a per-app CLI + SKILL.md + `--json` + registry is.

### 2.8 Edge0

**What it is.** A model runtime, not an agent. Streams MoE expert weights from SSD, predicts routing one step ahead with a trained "prerouter", recovers int4 loss with unmerged LoRA. Claims (README, own benchmarks, unverified by me): Edge0-35B-A3B at 14.9 to 17.7 tok/s decode with 2.9 GiB peak MLX allocator memory on an M4 Pro 24 GB; 8B-A1B at ~24 to 25 tok/s with 1.0 GiB. Has a Swift + MLX Swift iOS app (`ios/Sources/Edge0Core`, `Edge0MLX`) with an `ExpertTensorStore` and a `MappedFile` layer; 35B needs a repack of experts into sequential reads (`ios/tools/repack_experts.py`). Relevance: a possible bigger-than-Gemma local model for the Mac and, later, the iPhone. Context limits, tool-calling quality and checkpoint licenses are not verified.

### 2.9 swift-chat

Closed binary xcframework (`Package.swift` binaryTarget, checksum pinned), iOS 18+, Xcode 26.1+. Assistant style (`.chatStyle(.assistant)`, question rises to top, reply streams below) and `.messageAttachment { }` for custom cards (`Examples/SwiftChatDemo/.../AgentDemo.swift`). Cannot be read or modified, no macOS target listed (platforms: `.iOS(.v18)` only). Usable only as a shipped dependency under its license. Low value: Rick's own SwiftUI is more flexible.

---

## 3. Answers to the specific questions

### A. Agent harness (Hermes, OpenMausBot)

```
            HERMES                         OPENMAUSBOT
  loop:     own sync loop (Python)         none; wraps claude/codex CLIs
  plan:     todo tool, /goal judge,        routines + waits, chiefs delegate
            kanban board                   to bots
  memory:   2 small curated files,         MEMORY.md 200 lines + topic files,
            FTS5 session search,           word-match recall, nightly tidy,
            pluggable provider             dream, undo journal
  compact:  50% trigger, middle summary,   fold all but last 2 exchanges,
            usage anchors, cooldown        20s model summary, excerpt fallback
  learn:    background review fork,        skill-review.ts (port of Hermes)
            curator                        + memory capture
  approve:  hardline+dangerous+smart LLM   levels, broker, safety floor
  recover:  error classifier, pool,        watchdog, failover, repeat detector,
            fallback, grace call           first-reply rescue, steer queue
```

What makes each non-generic:
- **Hermes:** cache-prefix discipline as an architectural law; a learning loop that writes skills and memory in the background; progressive disclosure everywhere (skills index, tool search); plugin edges instead of a fat core; persona file and gateway presence on many channels.
- **OpenMausBot:** harness-level behaviors users feel: "nothing new" ticks cost zero tokens, the brief card appears only when it has something, memory is plain files the person can open and undo, truthful peer status, stop-then-steer, and routing of rooms by a sub-second decision model.

Rick-specific reading: Hermes' loop, compaction and memory conventions are the template. OpenMausBot's file memory, upkeep steps, code-only routine checks, waits and watchdogs are the template for the things Rick lacks outside the loop. Neither runs on an 8K context; sizes must be rescaled (see section 5 risks).

### B. Remote / mobile control

OpenMausBot is the only project with a real phone path (docs verified, sidecar code verified, iOS code absent).

```
 iPhone  --QR(token) or 6-digit code, 2 min TTL, 5 attempts-->  companion sidecar :8810
   |                                                              (default-deny route allowlist,
   |  routes: hosted HTTPS | Tailscale (MagicDNS) | LAN Bonjour    SSE/response scrubbing,
   |                                                              rejects browser Origin header)
   |  hosted HTTPS = outbound cloudflared tunnel from the Mac       |loopback
   |  guardian process owns gateway :8812 + cloudflared              v
   '--------------------------------------------------------> harness :8799 (loopback only)
```
- **Transport.** Three routes: hosted HTTPS via an outbound Cloudflare Tunnel (no router config, address leased and released after 1 to 4 h with no paired device), Tailscale (WireGuard path, HTTP allowed only for `ts.net` via ATS exception), LAN Bonjour as explicit fallback. Evidence: `docs/ios-companion.md` "Connectivity", `companion/src/mdns.ts`, `origin.ts`, `listener.ts`.
- **Pairing and auth.** `companion/src/devices.ts`: token in QR (high entropy, never persisted), 6-digit code lives 120 s with 5 attempts (`PAIRING_TTL_MS`, `MAX_PAIRING_ATTEMPTS`), only SHA-256 of the bearer token stored in `devices.json`, constant-time compare, max 20 devices, revocation from the Mac. Per-device capability flags default off (`cloudDesktopAccess`, `browserControlAccess`). Phone stores trust in Keychain, one credential per Mac.
- **Route policy.** `companion/src/routes.ts` is default-deny: a new harness route stays unreachable until listed. Purpose-built read and always-allow endpoints; general PATCH endpoints are not reachable. Always-allow works only for a server-issued key still on a pending approval.
- **Credential entry from phone.** RFC 9180 HPKE (P-256, HKDF-SHA256, AES-GCM) bound to device, bot, thread, message, target and a one-time key; QR pins the Mac's public key; refused over plain LAN HTTP.
- **Stream model.** SSE with cursor `<streamId>:<seq>`; `hello` frame says whether the gap was replayed; else hydrate newest page per visible chat; pagination for old pages; unknown kinds degrade safely.
- **Offline behavior.** Mac must be awake and the app running; optional "keep this computer awake" switch; hosted relay is not a transcript store and cannot wake a terminated iOS app. Alerts only while the app is open or briefly backgrounded; closed-app push needs APNs plus a relay and is explicitly NOT built. Phone web app (PWA) has no offline chat or push (`docs/phone-web-app.md`).
- **Phone as tool provider.** The phone long-polls `GET /api/phones/self/jobs` (20 s), leases, answers; bots see `PHONE_*` tools; sends open a compose sheet and go only when the person taps Send (`docs/ios-companion.md` "Phone apps as bot tools"; contract fixture `server/testing/fixtures/phone-jobs.json`).
- **Touch control of remote surfaces.** Pure `GestureCore` emitting normalized intents (0..1 coordinates), direct and trackpad modes (`docs/superpowers/specs/2026-09-18-mobile-touch-control-design.md`).
- **Message channels (Hermes).** Gateway adapters for ~25 platforms, DM pairing codes (8 chars, 1 h expiry, 3 pending, 5-failure lockout, `gateway/pairing.py`), outbound-only Relay WebSocket (`relay-connector-contract.md`, experimental).
- **Absent.** No project here uses CloudKit, iCloud, MultipeerConnectivity, APNs implementation or Handoff. Rick's Apple-only situation could use those; nothing in Ref shows how. Unverified: all of that.

### C. Background computer use

Mechanism, verified in `libs/cua-driver/rust/crates/platform-macos/src/` and `libs/cua-driver/docs/macos-background-input-v1-plan.md`:

```
 request(pid, CGWindowID)
   1. semantic AX action (AXPress, AXConfirm, set AXValue)       best, background safe
   2. exact browser/CDP target (bound to the window)
   3. window-local pointer: CGEvent stamped with window-local point + target pid + windowID,
        posted via SLEventPostToPid (private SkyLight, dlsym) with public CGEvent.postToPid fallback
   4. PID keyboard post, only with independent exact-delivery proof
   else: structured REFUSAL (never silently fall to global HID)
   OpenMausBot names its ladder: ax -> ax_fg -> cgevent -> cgevent_fg -> cgevent_hid
```
- **Private APIs used (all via `dlopen`/`dlsym`, one-time resolve, public fallback):** `SLEventPostToPid` (goes through `SLEventPostToPSN`, `CGSTickleActivityMonitor`, `IOHIDPostEvent`; public `CGEventPostToPid` skips the activity tickle so Chromium/Catalyst treat it as not live), `SLEventSetAuthenticationMessage` (macOS 14+ WindowServer gates synthetic keyboard on Chromium-like targets, an attached `SLSEventAuthenticationMessage` is built through an ObjC factory), `SLEventSetIntegerValueField`, `CGEventSetWindowLocation`, `SLPSSetFrontProcessWithOptions`, `SLPSPostEventRecordTo`, `SLPSStealKeyFocusReturningID` / `SLPSReleaseKeyFocusWithID`, `SLSCopySpacesForWindows`, `CGSGetActiveSpace`, `_AXUIElementGetWindow`. File: `src/input/skylight.rs` (1,753 lines), `src/input/mouse.rs`, `keyboard.rs`. The Hermes plugin docstring states the same risk: "private SkyLight SPIs that can break on OS updates" (`tools/computer_use/cua_backend.py`).
- **Support machinery that makes it feel invisible:** `ax/enablement.rs` flips `AXManualAccessibility` (falls back to `AXEnhancedUserInterface`) for Chromium/Electron then waits up to 4 s for the web AX tree, cached by pid + kernel start time. `focus_steal.rs` re-activates the previous front app when a launched app calls `NSApp.activate`. `key_focus_guard.rs` holds a per-process event tap on the user's app so an opened popup menu in a background app cannot steal key focus. `launch_app` instead of `open`. `invoke_menu` resolves menu paths without opening menus. Agent cursor: transparent click-through NSWindow at ~60 fps, `tiny_skia` rendered, spring/Dubins path motion (`cursor/overlay.rs`, `cua-cursor-motion`).
- **Permissions and identity.** TCC attributes a spawned child to the responsible process, so the driver must be spawned from the app's main process, not a helper daemon, with `CUA_DRIVER_EMBEDDED=1` (OpenMausBot `docs/computer-use-integration.md`, citing `EMBEDDING.md`). macOS 15 re-prompts for screen recording roughly monthly. Re-sign with own Team ID.
- **No virtual displays or VMs in the driver path.** `CGVirtualDisplay` appears nowhere in Cua. VM isolation is a separate product: Lume (Apple Virtualization Framework, `libs/lume`) and Cua Spaces. OpenMausBot offers a Local VM and cloud Boat desktops as separate providers, viewed through noVNC.
- **What fails, per app type** (`docs/action-support.md`, `docs/macos-background-input-v1-plan.md` non-goals):
  - Electron: scroll AX/PX refuses `background_unavailable`; PX drag only works from the app's main process with inspector on.
  - Tauri and WKWebView: click, type, key, hotkey, scroll deliver; PX drag refuses.
  - AppKit: background drag that starts an AppKit drag session refuses; SwiftUI transient popovers do not appear in targeted AX enumeration.
  - Minimized and hidden windows: safe AX actions and one-shot capture only; raw key commits refused.
  - Off-Space windows absent from the process's `AXWindows` are observation only. No Space switching.
  - Multi-window apps: process-scoped key events can hit a sibling window; v1 plan refuses unless exact delivery is proved.
  - Games, Metal surfaces, protected video, secure input fields: out of scope.
  - Menu key equivalents (cmd-S etc.) never reach menus from background key events; driver uses the app's scripting interface, needs Automation permission once.
  - Browser shortcuts like cmd-L and tab switching steal focus even when pid-targeted (`MACOS.md`).
- **Peekaboo (Swift) uses the same route family** with `SLEventPostToPid` via dlsym and a public fallback, AX first for single left clicks, window-routed events for right/double click, and refuses foreground without consent.
- **Codex-style:** no Codex source here. OpenMausBot drives Codex over its CLI, but computer use there is still `cua-driver`.

Rick already vendors the driver, so the useful deltas are the contract (exact `(pid, windowID)`, refusal codes instead of silent fallback), the Chromium AX enablement, focus guards, and the embedding/TCC rule.

### D. App connection on demand

| Project | How it discovers/connects | Evidence |
|---|---|---|
| OpenMausBot | Composio brokered OAuth (500+ apps) with explicit account labels; custom stdio/URL MCP servers; MCP directory pattern `search_tools`/`describe_tool`/`call_tool` capped at 40 listed tools / 100k chars; MCP Apps UI discovery cached 7 days; phone apps as `PHONE_*` tools | `docs/composio.md`, `server/mcp-directory.ts`, `server/mcp-app-catalog.ts`, `docs/custom-mcp-servers.md` |
| Hermes | MCP client with OAuth and schema cache, optional MCP catalog (`optional-mcps/`, ~50 vendor configs), plugin catalog, skills with `prerequisites.commands` that wrap CLIs (`imsg`, `remindctl`), tool search progressive disclosure | `tools/mcp_tool*.py`, `optional-mcps/`, `skills/apple/*/SKILL.md`, `features/tool-search.md` |
| CLI-Anything | Registry JSON with `install_cmd`, `entry_point`, `skill_md`, category; `cli-hub search/install`; each CLI ships SKILL.md and `--json`; "matrix" capability-by-provider files | `registry.json`, `cli-hub/cli_hub/registry.py`, `cli-hub-meta-skill/SKILL.md` |
| Peekaboo / Cua | Not app connectors; they drive any app through AX, menus (`invoke_menu`), and scripting (Automation) | `docs/action-support.md` |

Rick relevant: Rick already has MCP, shortcuts and SKILL.md. Missing pieces are (1) a deferred-tool layer so many MCP tools do not eat an 8K context (Hermes tool-search, OpenMausBot directory), (2) a per-tool allow/exclude selector (OpenMausBot tool-selection), (3) a prerequisite probe in skills (`prerequisites.commands`) so Rick can say "install `remindctl`" instead of failing. App Intents discovery is not covered by any project here.

### E. DigUp indexing (exact techniques)

Verified in `DigUp-main/Sources/DigUpKit/*` and `DigUpApp/*`.

```
 chosen folders --FSEvents (0.25s latency; code folders 2s)--> debounce --> Crawler.walk
     -> reconcile by (device,inode,size,mtime): new / changed / MOVED (re-path, no re-embed) / removed
     -> queue ordered screenshot > image > pdf > doc > audio > video
     -> Extractors -> segments -> Embedder (llama.cpp, EmbeddingGemma 2, in-process or worker)
     -> SQLite: files, segments(vec BLOB fp16 768), fts5
 query -> embed ("task: search result | query: ...") -> brute-force cosine over mmap'd fp16 matrix
       + FTS5 bm25  -> z-score meaning gate + word coverage fusion
```
- **Crawl and filters.** `Crawler.swift`, `Rules.swift`: only user-chosen folders; never reads keys, certs, hidden folders, apps, caches; skips dataset-like folders; inside code projects only screenshots unless code search is on; never downloads cloud-only files. Report counts skipped files by reason per folder.
- **Watchers.** `DigUpApp/FolderWatcher.swift`: file-level FSEvents (`kFSEventStreamCreateFlagFileEvents`, `NoDefer`), hidden files ignored; engine debounces (`Engine.swift` latency 0.25 s for the main watcher, 2 s for code). A new file is searchable seconds after landing.
- **Incremental update.** `Indexer.swift`: file identity is `device:inode` plus size and mtime within 1 ms. Moves are re-pathed without re-embedding. Index has a fingerprint (model@revision, runtime, dtype plus extraction budgets); a mismatch forces a rebuild or throws (`adopt`), so vectors from different settings never mix. Schema `user_version` 5 with one migration per change.
- **First-pass cost control.** `PowerPolicy.swift`: backfill waits for thermal state nominal/fair, no Low Power Mode, and AC power if configured; event driven (IOPS run-loop source, thermal and power-state notifications), no polling. Long files read in steps (PDF first 30 pages, rest later; docs 40 chunks; caps 5,000 pages/chunks). `Estimator.swift`, `MeasuredCosts.swift` show time per folder measured on the machine.
- **Extraction (macOS path).** `Platform/Apple/Extractors+Apple.swift`: ImageIO, Vision `VNRecognizeTextRequest` (.accurate) for screenshot OCR, PDFKit text per page, pages under 200 chars embedded as rendered images (`minPageText`), Cocoa text system for rtf/doc/html; `OfficeText.swift` unzips docx/odt/xlsx/pptx/ods/odp with miniz. Media via AVFoundation: audio windows 30 s with 25 s hop, video one frame every 3 s with near-duplicate dropping plus soundtrack. Code: stretches of whole lines, 1,800 chars (`CodeExtractor.swift`), separate `code.sqlite`.
- **Embeddings.** `LlamaRuntime/LlamaEmbedder.swift`: llama.cpp linked statically with Metal, EmbeddingGemma 2 (740M params, 768-d, text+image+audio+video in one space, 865 MB download per README). Task prompts from the model card (`Model.swift` `Prompts`). Vision token budgets per kind (photo 140, screenshot 280, page 280, frame 70).
- **Vector store: none.** Vectors are fp16 BLOBs in the same SQLite file as rows (crash-consistent). `Searcher.swift` loads them into an mmap'd float16 matrix and brute-force scores in float32 blocks of 1,024 rows. Measured in code comments: ~20k vectors ~30 MB; 70k vectors 108 MB in fp16 vs 215 MB fp32 for ~2 ms more per query; keystroke search is a few ms at this scale. `releaseVectors()` munmaps to really free memory when idle.
- **Keyword.** FTS5 with tokenizer `porter unicode61 remove_diacritics 2 categories 'L* N* Co M*'` (marks count as letters so Bengali/Arabic words survive); `bm25(fts, 3.0, 1.0)` name weighted 3x; prefix expansion for words not in the index; `PRAGMA mmap_size = 1GB` (comment: ~2x faster keystroke search). `SearchText.swift` normalizes Arabic/Bengali.
- **Ranking.** Not RRF. Per-query z-score of cosine per modality (text scores run higher than image/audio, measured 0.75 to 0.86 vs 0.67 to 0.78), candidates need z >= 2.0 or at least half of query words; score = meaning z + word weight (2.0, code 1.0) x coverage^1.5 + kind-hint bonus; lookups (codes, IDs) flip weights to 0.5/4.0. Comment cites their own evals: beats RRF, R@1 0.88 vs 0.73 synthetic, 0.86 vs 0.82 real (`evals/*.json`). Gives an honest "nothing found".
- **Not used:** Spotlight/MDQuery, Core Spotlight, NaturalLanguage `NLEmbedding`, sqlite-vec (grep confirmed none).

Mapping to native Swift for Rick:

| DigUp piece | Native option | Verdict |
|---|---|---|
| Crawler + inode reconcile | FileManager enumerator, same logic | direct port (S) |
| FSEvents watcher | same API (CoreServices) | direct port (S) |
| SQLite FTS5 | system SQLite has FTS5 on macOS/iOS | direct port (S) |
| fp16 matrix brute force | Accelerate/vDSP or plain loop; no sqlite-vec needed up to ~100k vectors | direct port (S to M) |
| EmbeddingGemma via llama.cpp | MLX Swift embedding model or Apple NaturalLanguage `NLContextualEmbedding` for a tiny text-only start | M to L; model memory competes with the 8K/16K chat model, so decide whether embeddings are worth the RAM. Unverified: whether Apple's framework embeddings match quality. |
| Vision OCR, PDFKit, AVFoundation | same frameworks | direct (S) |
| Spotlight / Core Spotlight | not used by DigUp; `NSMetadataQuery` would give a zero-index baseline for `@file` mentions | my suggestion, unverified here |
| Power/thermal gating | `ProcessInfo.thermalState`, `isLowPowerModeEnabled`, IOPS | direct (S) |

For Rick's `@`-mentions and file search, the cheap route is FTS5 over names + extracted text with this tokenizer, then add vectors only if recall is poor.

### F. open-intelligent-ui (generative UI protocol)

```
 model --streams--> OpenUI Lang text  (one "id = Expr" statement per line, root = Col(...))
        parser re-parses on every chunk; refs may be used before defined (hoisting)
        -> React renders from a registered component library (positional args, typed by zod)
        state: $vars (two-way bound inputs), @functions (59 + built-ins), @actions
        button -> @ToAssistant("msg", ctx) -> new user turn with form values as hidden context
```
- **Emission.** Entire response is the DSL, no prose (`src/generated/system-prompt.txt` rules 1 to 16). Statements are positional (`Comp(arg1, arg2)`), colon syntax "silently breaks". Unreferenced variables are silently dropped. Streaming order guidance: `root` first, then `$state`, components, data last, so the shell appears immediately. Prompt is generated from the library spec (`generateSystemPrompt`, `src/lib/chat-handler.ts`); **33.8 KB, "about 8,000 tokens"** per README. Gateway path validates and corrects output; direct/Ollama path renders as written (README "What changes with a local model").
- **Component schema.** `src/lib/library.ts` lists ~60 components: layout (Col, Row, Box, Grid, Card, Carousel, Popover), text, inputs (Slider, RadioGroup, DatePicker, Timer, Form), data (Table, Chart, Map, MapMarker), media (SearchImage, Image, Icon), Svg primitives, `HtmlView`. Each is `defineComponent({name, props: zod, description, component})`. Action steps: `@ToAssistant`, `@OpenUrl`, `@Set`, `@Reset`, `@CopyToClipboard`.
- **Streaming.** Re-parse per chunk; pending refs resolve as definitions arrive (progressive top-down reveal). `useIsStreaming()` lets components pause expensive work.
- **Security.** `HtmlView` is an iframe with `sandbox` scripts only, opaque origin (no `allow-same-origin`), CSP `default-src 'none'`, script CDNs allow-listed (jsdelivr, unpkg, cdnjs, esm.sh), `connect-src` limited to CDNs, `form-action 'none'`, `frame-src 'none'`, height clamp 80 to 2400 (`html-view.tsx`). `/api/chat` has same-origin check, body cap 1 MB, 60 items, 16k output tokens, server builds the prompt so "trusted instructions never come from the browser" (`chat-handler.ts`, `same-origin.ts`). Closed function set ("do NOT invent new ones") so there is no `eval`. Not covered: URL scheme allow-list for `@OpenUrl` beyond the prompt text (parser is not in snapshot, unverified).
- **State.** Conversation in localStorage (`src/lib/chat-storage.tsx`).
- **Second reference in OpenMausBot, smaller and more native-friendly.** `shared/widget.ts`: JSON node tree whose names follow ChatKit components, hard limits (32,000 bytes, 250 nodes, depth 10, 60 table rows, 100 chart rows, 6 images), icon-name allow-list, actions typed `{type, payload}` with payload capped 2,000 bytes, secret redaction of every string and of values whose key names a secret (`server/chat-widgets.ts`), a text fallback stored with every widget for old clients and for model context. Plus `show_html` and MCP Apps (`ui://` resources, SEP-1865) in sandboxed frames (`docs/superpowers/specs/2026-10-14-chat-apps-design.md`).

What a native SwiftUI equivalent needs:
1. A closed component enum with `Codable` payloads (Text, Row, Col, Card, List, Table, Chart via Swift Charts, Button, Input, Slider, Image, Map via MapKit) and a hard budget like `WIDGET_LIMITS`.
2. A decoder strategy: JSON tree (simple, matches Apple's guided generation, my inference, API idiom not verified) or the line DSL (needs a streaming tolerant parser, hoisting, expression evaluator, reactive `$var` store, closed function table). The DSL is the large piece (L). The JSON tree is M.
3. A compact prompt. 8K tokens of DSL spec will not fit an 8K to 16K context. Ship a 10 to 15 component subset with 2 examples, or use constrained decoding so no spec prose is needed.
4. A text fallback per widget so the transcript and later turns never carry the tree.
5. Action routing: a press becomes a normal user message plus hidden context, not a direct tool call (both projects do this), and tapped actions are validated server-side against ids that exist.
6. `WKWebView` sandbox for any HTML view: nonpersistent data store, no navigation delegate escapes, CSP via `<meta>`, no JS bridge by default.
7. Redaction pass on every string before storing.

### G. Other standout features Rick should consider

- Zero-token proactive checks (OpenMausBot `docs/proactive-routines.md`) and `wait_until` (waits spec). Fits a local model: the model runs only when plain code finds something.
- `Saved steps`: record host-computer tool calls and replay them by element label with no model (OpenMausBot spec `2026-10-27-saved-steps-design.md`). Credits Atticus (MIT, not in Ref), "we take the idea, not the code".
- Prompt-prefix discipline and frozen-snapshot memory (Hermes). Decisive for MLX KV reuse.
- Tool search / deferred tool schemas (Hermes `tool-search.md`, OpenMausBot `mcp-directory.ts`).
- `/goal` judge loop and idle-only `/heartbeat` (Hermes).
- Smart approvals with an untrusted-command-safe guardian prompt (Hermes `tools/approval_smart.py`), usable with on-device model as a classifier.
- Credential vault where the model never sees the secret (Hermes `credential-vault.md`) and HPKE phone credential entry (OpenMausBot).
- Memory with undo journal and a gauge (OpenMausBot) plus "quote the user's words" rule for learned preferences.
- Spoken register rewrite for TTS (OpenMausBot `tts/speech-text.ts`) for Rick's missing TTS, then `AVSpeechSynthesizer` instead of cloud voices. Half-duplex call mode.
- Exact-observation contract: snapshot id binds action to observation (Peekaboo).
- Sentinel-style error signature grouping (normalize paths, numbers, UUIDs before hashing) for the tool-failure ledger Rick already has.
- Shareable team/skill packages as one Markdown file with YAML frontmatter, secrets stripped (OpenMausBot).

---

## 4. Borrow table

Effort: S under 2 days, M about a week, L multi-week. License column is what constrains reuse; "idea only" means do not copy code.

| # | Borrow | Source files | License | Effort | Notes |
|---|---|---|---|---|---|
| 1 | Compaction recipe: fold all but last N exchanges, deterministic excerpt fallback, timeout + abort, "summary is data" prompt | `OpenMausBot-main/server/compaction-summary.ts`, `context-rebuild.ts`; Hermes `agent/context_compressor.py`, `compression_marker.py` | Apache 2.0 (OMB, keep NOTICE) / MIT (Hermes) | M | Rescale for 8K: trigger around 60 to 70% of the window; summarize with the same on-device model; tool outputs pruned first (Hermes). |
| 2 | Tool result pruning and spill to disk | OMB `server/tool-result-spill.ts`, `mcp-result-budget.ts`; Hermes `agent/context_compressor_prune.py` | Apache / MIT | S | Fixes "tool calls dropped from later turns" without full history. |
| 3 | Memory files + budgeted load + topic index + undo journal | OMB `server/memory-store.ts`, `memory-entries.ts`, `memory-journal.ts`, `workspace.ts`, `docs/memory.md`; Hermes `tools/memory_tool.py` | Apache / MIT | M | Use Hermes size caps (2.2 KB + 1.4 KB), not 24 KB, for 8K. |
| 4 | Memory capture with quote-evidence rule, nightly tidy, dream step | OMB `memory-capture.ts`, `memory-tidy.ts`, `memory-dream.ts` | Apache 2.0 | M | Needs a small-model JSON call; Foundation Models guided generation could fit (unverified). |
| 5 | Background review fork for skills/memory | Hermes `agent/background_review.py`, `agent/curator.py`; OMB `skill-review.ts` | MIT / Apache (OMB header credits Hermes) | M to L | Keep MIT notice if code is adapted. |
| 6 | Session search over past turns | Hermes `hermes_state_schema.py`, `tools/session_search_tool.py`; DigUp FTS5 tokenizer in `IndexStore.swift` | MIT / MIT | S | SQLite FTS5 table of past turns; add `since/until` args (OMB). |
| 7 | Iteration budget, grace call, interruptible call, error classifier | Hermes `agent/iteration_budget.py`, `error_classifier.py`, `turn_stop_gates.py` | MIT | S to M | Rick's loop is owned by LanguageModelSession, so budget must wrap tool execution, not the loop. |
| 8 | Turn watchdog, first-reply rescue, repeat detector, steer queue | OMB `turn-watchdog.ts`, `first-reply-rescue.ts`, `repeat-detector.ts`, `steer-queue.ts` | Apache 2.0 | S each | Pure logic, small. |
| 9 | Routines with code-only checks and structured "quiet" | OMB `routines.ts`, `routine-due.ts`, `routine-check-pacing.ts`, `docs/proactive-routines.md`, `docs/routine-schedules.md` | Apache 2.0 | M | Swift: `BGTaskScheduler` on iOS, a launch agent or in-app timer on Mac (API idiom unverified). |
| 10 | `wait_until` code-only waits (SSRF-safe URL check) | `docs/superpowers/specs/2026-10-27-waits-design.md` | Apache 2.0 (design doc) | S to M | Idea plus spec; no code needed from them. |
| 11 | Saved steps replay by label | `docs/superpowers/specs/2026-10-27-saved-steps-design.md`, `server/saved-steps/` | Apache 2.0 | M | Rick already has Cua; record driver calls, replay by app + window title + AX label. |
| 12 | Deferred tool schemas (tool_search/describe/call) and allow/exclude selectors | Hermes `website/docs/user-guide/features/tool-search.md`; OMB `server/mcp-directory.ts`, `docs/tool-selection.md`, `shared/tool-name.ts` | MIT / Apache | M | High value for 8K context. |
| 13 | Smart approval classifier | Hermes `tools/approval_smart.py`, `approval_detection.py`, `approval_floors.py` | MIT | S | Hardline pattern list is portable as data. |
| 14 | Plain-words one-time consent before host computer use | OMB `server/your-computer-consent.ts` | Apache 2.0 | S | |
| 15 | Phone pairing: QR token + 6-digit code, hash-only token store, default-deny route allowlist, device flags | OMB `companion/src/devices.ts`, `routes.ts`, `proxy.ts`, `docs/ios-companion.md` | Apache 2.0 | M (design) | Native swap: Network.framework + Bonjour + CryptoKit; HPKE exists in CryptoKit (verify current API). |
| 16 | Resumable event stream with cursor and hydrate | OMB `docs/ios-companion.md` "Stream and state model", `companion/src/proxy.ts` | Apache 2.0 | M | |
| 17 | Cursor-based gesture core for remote surface | OMB `docs/superpowers/specs/2026-09-18-mobile-touch-control-design.md` | Apache 2.0 | M | Only if Rick streams the Mac screen to the phone. |
| 18 | Background input exact-window contract and Swift SPI shim | Peekaboo `BackgroundInputDriver.swift`, `WindowRoutedPointerDriver.swift`; Cua `skylight.rs`, `docs/macos-background-input-v1-plan.md` | MIT / MIT | S (read, align) to M | Rick already has Cua; adopt contract and refusal codes. |
| 19 | Chromium AX enablement, focus-steal guard, key-focus guard | Cua `ax/enablement.rs`, `focus_steal.rs`, `key_focus_guard.rs` | MIT | already vendored | Check Rick's vendored version includes them. |
| 20 | Agent cursor overlay with spring/Dubins motion | Cua `cursor/overlay.rs`, `crates/cua-cursor-motion` | MIT | M | Rust; native SwiftUI/CALayer re-implementation is M. Spaces notch UI is FSL: do not copy. |
| 21 | File index: crawler, FSEvents, inode reconcile, FTS5, fp16 brute-force vectors, hybrid z-score ranking, power policy | DigUp `Sources/DigUpKit/{Crawler,Indexer,IndexStore,Searcher,Rules,Vectors}.swift`, `DigUpApp/{FolderWatcher,PowerPolicy,Engine}.swift` | MIT | M (text only) to L (multimodal) | Best port candidate. Model choice is the open question. |
| 22 | OCR for screenshots and PDF page fallback | DigUp `Platform/Apple/Extractors+Apple.swift` | MIT | S | |
| 23 | Widget JSON tree with hard limits, redaction and text fallback | OMB `shared/widget.ts`, `server/chat-widgets.ts` | Apache 2.0 | M | Best fit for native SwiftUI renderer. |
| 24 | OpenUI Lang DSL idea (streaming, hoisting, $state, closed functions) | open-intelligent-ui `src/generated/system-prompt.txt`, `src/lib/library.ts` | MIT | L | Prompt too big for 8K. Library parser not in snapshot. |
| 25 | HTML view sandbox recipe | `src/lib/components/html-view.tsx` | MIT | S (WKWebView equivalent) | |
| 26 | Spoken-register rewrite for TTS | OMB `server/tts/speech-text.ts`, `docs/voice-mode.md` | Apache 2.0 | S | |
| 27 | SKILL.md prerequisites and per-app CLI registry pattern | Hermes `skills/apple/*/SKILL.md`; CLI-Anything `registry.json`, `cli-hub/` | MIT / Apache 2.0 | S | Python CLIs themselves do not port. `imsg`, `remindctl` are external binaries (licenses not checked). |
| 28 | Sentinel signature grouping | OMB `server/sentinel/`, `docs/sentinel.md` | Apache 2.0 | S | |
| 29 | MoE streaming model for bigger local model | Edge0 `ios/Sources/Edge0Core`, `Edge0MLX`, docs | Apache 2.0 | L | Verify tool-calling quality, context size and checkpoint licenses first. |

License handling: MIT and Apache 2.0 both allow reuse with notice (Apache also requires NOTICE and change statements). Do not copy: anything under `OpenMausBot-main/enterprise/`, Cua Spaces and `spaces-notch-swift` (FSL-1.1-MIT, competing-use restriction, MIT after two years), swift-chat (proprietary binary). Several OMB specs say "idea only, no code" about their own sources (Atticus, October Bus); credit the idea, not copy.

---

## 5. Risks, unverified, absent, not covered

Absent from Ref (do not assume):
- No iOS/Android source for OpenMausBot (`ios/`, `android/` missing). `CompanionCore` Swift is unverified.
- No Codex source. No Muse source (OpenMausBot is the stand-in).
- Peekaboo submodules empty (AXorcist, Tachikoma, Commander, Swiftdansi, TauTUI), so its agent loop and provider layer are unseen.
- OpenUI parser/renderer packages (`@openuidev/*`) are not in the snapshot.
- No project shows CloudKit, APNs, Handoff, Siri/App Intents, Core Spotlight, `NLEmbedding`, or Apple Foundation Models usage. Any Rick-native suggestion that cites these is mine, not evidence from Ref.
- No on-device-LLM agent with 8K context exists here. All harness numbers (200 lines, 24 KB, 6,000-char recall, 8K-token UI prompt, 50% compaction) assume cloud-size contexts and must be rescaled.

Unverified claims copied from READMEs: all benchmark numbers (Edge0, DigUp speed), model licenses (EmbeddingGemma 2, Edge0 checkpoints), "500+ apps through Composio", hosted-tunnel behavior, App Store status.

Not covered or only skimmed (sizable):
- Hermes: `gateway/` platform adapters (~25), `apps/desktop` Electron, `plugins/kanban`, `hermes_state_*` (about 80 files of session DB engineering), `tests/`, `evals/`, `website/` guides beyond the ~25 pages I read. I did not run `scripts/check` or any tests.
- OpenMausBot: `electron/` (hundreds of files, mostly cloud/billing/sync), `enterprise/`, `cloudflare/`, `connector/`, `src/` UI components, thousands of test files. Only the files named above were read.
- cua: `libs/cua-bench*`, `cua-s1`, `kasm`, `xfce*`, `qemu-docker`, `lumier`, Windows/Linux platform crates, `apps/cua-spaces-*`, `libs/cuabot`, Python/TS/Kotlin SDKs. Only the macOS driver path and docs were verified.
- CLI-Anything: I read the SOP, registry, meta-skill. I did not open individual harnesses beyond directory listings.
- Edge0: architecture docs (`docs/moe.md`, `prerouter.md`, `streaming.md`) and the paper were not read.
- Peekaboo: only the background input files and architecture docs.

Highest-risk items if Rick copies blindly:
1. Private SkyLight SPIs break on OS updates (Cua and Hermes both say so). Rick is macOS 27 only, so keep a version gate and the public `CGEvent.postToPid` fallback.
2. OpenMausBot default approval level is Full access. Do not copy the default.
3. Hermes prompt-cache invariants assume a cloud prefix cache. The local equivalent (KV prefix reuse in MLX, Apple FM session transcript) is unverified in this audit.
4. DigUp's model is 865 MB and runs a second model beside the chat model. Memory pressure on an 8-16K context device is the real constraint.
