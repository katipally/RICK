# Rick harness study and spec (read-only study, 2026-11-01)

Legend: [V] verified in code or SDK file on this machine. [I] inferred or my design. [U] unverified or needs a spike.
Paths: OMB = /Users/yashwanthreddy/Desktop/Project-RICK/Ref/OpenMausBot-main. HER = .../Ref/hermes-agent-main. RICK = .../RICK. Kit = RICK/Packages/RickKit/Sources. FABER = /Users/yashwanthreddy/Desktop/Faber.
Nothing under Desktop was edited. Nothing was built or run. Context files 01 to 04 and rick-plan.html were read first; phase names below (P0 to P6) come from rick-plan.html section 7.

```
 THE ONE-PAGE ANSWER

   OMB  = harness around other people's agent CLIs  (owns everything EXCEPT the model loop)
   Rick = should own the loop AND be a harness      (and can still delegate to Codex / Claude Code)

   iPhone    CLI (rick)     Notch
      \         |          /
       \        |         /          one typed event stream + one command set
        +---- Rick.app (RickEngine, TCC identity, login item) ----+
              TurnLoop -> Router(on-device | PCC | BYO) -> ToolRuntime(gate, audit, undo)
              TaskStore (GRDB)   Hands (AX/CUA)   Browser (CDP)   AgentBridge (codex/claude)
```

---------------------------------------------------------------------------
# PART 1. How OpenMausBot really works

## 1.1 Process model [V]

```
 Electron main (electron/main.mjs, 3246 lines)
   |  owns: UI windows, cua-driver (TCC), power blocker, tray, IPC
   |-- utilityProcess.fork(server entry)   main.mjs:1164   HARNESS, 127.0.0.1:8799 (main.mjs:135)
   |        server/index.ts = 15,793 lines (wc), SQLite messages.db + runtime.db, spawns the agent CLIs
   |-- utilityProcess.fork(companion)      electron/companion.mjs:175  SIDECAR :8810, control :8811 (companion.mjs:14-15)
   |        only part that listens off-machine; default-deny route allowlist
   |-- cua-driver (Rust)  spawned by MAIN, never by the server  (docs/computer-use-integration.md, rule 1)
   '-- WebContentsView pool (Electron's Chromium) driven by webContents.debugger = CDP
```
- Supervision: `serverSupervisor.watch(proc)` and `pollServerIdentity` (main.mjs:1197-1203), up to 2 rounds over a port list with 2.5 s pause (main.mjs:1221-1235). Child env carries OMB_DATA_DIR, a per-launch token, OMB_DESKTOP_PARENT=1 (main.mjs:1139-1152).
- Keep awake: `powerSaveBlocker.start("prevent-app-suspension")` when companion and keepAwake are both on (main.mjs:491-497).
- Same server also runs headless: `npx openmausbot` (package.json scripts "omb"; README line 478-485).
- TCC rule worth copying: the driver must be spawned from the app's main process. OMB states it as rule 1 in docs/computer-use-integration.md: spawned from a Node gateway the identity silently becomes the gateway's. Rick already does this (RChat/EmbeddedCUADriver.swift).

## 1.2 One task end to end [V unless marked]

```
 phone/UI
   | POST /api/bots/:id/messages            companion/src/routes.ts:101 (allowlisted), also :85 GET /api/events
   v
 sidecar :8810 (proxy.ts: scrub SSE + responses, device bearer = sha256 stored, devices.ts:48-49)
   | loopback
   v
 harness :8799  routes/bot-messages.ts:303  -> startTurn()                       index.ts:7646
   |  checks: thread busy, per-bot thread cap, budget, provider alive, approval level, tool scope  (7646-7790)
   |  watchdog.watch(thread)                                                      index.ts:~7892
   |  compactConversation()  (fold all but last 2 exchanges)                      index.ts:~7914
   |  selectReplay + buildTurnContext  (resume cursor or rebuilt transcript)     index.ts:~7941-7990
   |  autoRecallPrompt  (memory notes + past passages, put in the USER message)  index.ts:8536-8560
   |  integrations: agents MCP, browser MCP, computer MCP, composio, custom MCP  index.ts:8028-8100
   v
 instance.adapter.sendTurn(SendTurnInput)    contracts.ts:231 (ProviderAdapter), :284        index.ts:8555
   |  driver spawns the CLI (claude / codex app-server / ACP / API loop)
   v
 CLI agent loop (not OMB's)  <--stdio JSON-->  driver normalizes into RuntimeEvent    shared/runtime-events.ts:39
   |  tool call -> CLI asks permission -> OMB broker  ->  request.opened  -> card in UI/phone
   |  tool call -> MCP server OMB mounted (agents, browser, computer proxy, memory...)  -> harness code
   v
 events -> store (SQLite + NDJSON) -> SSE fanout (index.ts:~14997-15012, id=<streamId>:<seq>, Last-Event-ID replay)
   |  turn.completed -> settle: memory capture (idle 2 min or 6 turns), skill review, drain queued sends
   v
 phone UI folds the SSE stream into the thread
```

Step detail with evidence:
1. **Arrival.** Phone talks to the sidecar, which only forwards allowlisted routes (companion/src/routes.ts:1-3 "Default deny"). Desktop UI talks to :8799 directly with the same routes.
2. **Routing.** `startTurn` is one function with about 60 options (index.ts:7646-7705). It refuses a second turn on a busy thread (409 `thread_busy`, index.ts:~7745) and caps parallel threads per bot.
3. **Which CLI.** The bot's `modelSelection.instanceId` resolves to a `ProviderInstance` in a registry (index.ts:~7731). Driver list is `BUILT_IN_DRIVERS` (server/drivers/builtIn.ts): 25 drivers, including claude, codex, grok, gemini, kimi, droid, cursor, opencode, qwen, hermes (ACP), cline, copilot, pi, openai-compat, mistral, groq, cerebras, deepseek, minimax, meta, muse-code, antigravity.
4. **Launch (Claude Code)** [V server/drivers/claude.ts]: argv is `-p --output-format stream-json --input-format stream-json --verbose --include-partial-messages --permission-mode <m>` (1048-1054), plus `--permission-prompt-tool mcp__ogb__approve` unless the mode is bypass (1171-1173), `--mcp-config <0600 temp file>` and `--allowedTools` (1180-1184), `--resume <session>` or `--session-id` (1356-1357), `--append-system-prompt-file`, `--strict-mcp-config`, `--setting-sources project`, flags gated by CLI version probes (floors table at 205-215, `--help` probe 850-863). One long-lived process per thread; steering writes a user message into stdin.
5. **Launch (Codex)** [V codex.ts]: `codex app-server` JSON-RPC over NDJSON stdio (header line 5, spawn ~672-779). Approval params are explicit on every turn (codex.ts:281-306) and OMB re-reads the resolved sandbox and refuses to start if Codex did not apply the requested one (codex.ts:310-319). Launch slots are limited to `cpus()` at a time because many app-servers starting together time out their MCP servers (codex-process.ts:6-12).
6. **Others.** ACP agents share `acp/core.ts` (1755 lines): per-agent files are thin (gemini.ts 82 lines, copilot 226). Hermes itself is an ACP agent (`acp/hermes.ts`; HER has `acp_adapter/`). Muse Code uses Meta's own MSP protocol via an SDK (drivers/muse-code.ts:1-12). API-key engines use OMB's OWN loop: `drivers/openai-chat.ts` with `MAX_CHAT_ROUNDS = 64` (line 159, loop at 658), secret masking in the stream (665-680), retry classifier and backoff imported from `retry.ts`.
7. **Tools reach the CLI through MCP.** OMB mounts stdio MCP servers it controls: `agents` (list_bots, coordinate_bots, wait, widgets, research, pages; drivers/agents-mcp.ts:1-30), `browser`, `localComputer` (a proxy that forwards to the driver socket owned by Electron main), `phone`, `data`, composio apps, user MCP servers. The list is the `integrations` field of `SendTurnInput` (contracts.ts:~140-185). Each server gets tool scope filtering (`canUseMcpServer`, claude.ts:~1160). Permission prompts reach OMB through its own MCP tool `ogb` over a unix socket (server/permission-proxy.ts:1-2).
8. **Events.** Every driver emits the same `RuntimeEvent` union (shared/runtime-events.ts:39-200): session.started, turn.started/retrying/completed, cap.exhausted, turn.wait_started/ended, item.started/updated/output/completed, content.delta (assistant_text or reasoning_text), request.opened/resolved (permission or question), thread.token-usage.updated, runtime.error/notice. UI folds one SSE stream; backpressure drops only `screen` frames, other events disconnect the client so it replays by cursor (sse-fanout.ts:11-27).
9. **Approvals.** CLI asks, broker emits `request.opened`, a card shows on every surface, answer arrives at `POST /api/threads/:id/respond` (routes/bot-messages.ts:584) with behavior allow/deny/answer, stale requests refused. Phone answers through the sidecar allowlist (routes.ts:103).
10. **Memory and skills after the turn.** Recall is injected into the user message so the prompt prefix stays stable (index.ts:8536-8560). Capture waits for quiet (memory-capture.ts), skill review runs after a delivered reply (skill-review.ts:1-20, MAX_REVIEW_CHANGES 3, 3 min timeout).
11. **Result to phone.** Same SSE stream; sidecar scrubs; phone hydrates newest page if the cursor fell off the buffer (index.ts:~15005-15012 comment "no partial replay"). Closed-app push is NOT built (02-ref-audit B).

## 1.3 Sessions, resume, multi-agent [V]
- A "session" is the CLI's own: `resumeCursor` is the provider's session id (contracts.ts SendTurnInput). OMB decides per turn whether to resume or rebuild: `engineIsFresh`, `strictResume`, `handedMessages` (index.ts:7957-8000). If a provider refuses the cursor it sends `recoveryText` once on a fresh session (contracts.ts:~170). Steering on a live process uses `steer()` with outcomes steered / refused / indeterminate (the third forbids re-queueing so nothing runs twice, contracts.ts:~290).
- Durable work tree: `server/runtime/` implements an `Assignment` record (rootId, parentId, depth, status queued/running/waiting/needs_input/completed/failed/cancelled) in `runtime.db` with an append-only `assignment_events` table; ten invariants asserted after every scenario (docs/runtime-contract.md sections 1, 2, 7). Restart policy: rerun a cut turn once only if it had not acted outward (sent, posted, pushed, paid), else fail `interrupted` (section 5). Three budgets per root (requests, executions, wakes) and three clocks (queue, root stall, turn stall on a monotonic clock so sleep is not a stall) (section 6).
- Bots, rooms, Chief of Staff, `coordinate_bots`, mailbox with 24 h expiry [02-ref-audit]; routing of un-@mentioned room messages by a fast decision model with 1.5 s fallback [docs/decision-model.md, not re-read].

## 1.4 Background, scheduled, waits, watchdogs [V]
- Routines: server/routines.ts (1570 lines), cron via explicit timezone (routine-schedules.ts:45,114,176), code-only checks before any model call so a quiet tick costs zero tokens (docs/proactive-routines.md).
- Waits: server/waits.ts, `WAIT_TICK_MS 5s`, URL check 60 s with backoff to 15 min, limits 10 per bot and 50 total (waits.ts:~17-19). Probes are plain code (wait-probes.ts).
- Watchdog: turn silent for `TURN_STALL_MS` 20 min, or `TOOL_STALL_MS` 2 h with a tool visibly running (index.ts:5049-5050); waiting on human or computer is exempt (turn-watchdog.ts:1-8). Also first-reply-rescue.ts (175 lines), repeat-detector.ts, limit-failover.ts, automatic-recovery.ts, resume-recovery.ts, out-of-process sentinel/.
- Stop and steer: `POST /api/bots/:id/interrupt` (routes/bot-messages.ts:706) -> `stopThreadForPerson`; double-click stop is idempotent via `stopReachesLiveTurn`. Mid-turn sends queue off-transcript and survive Stop (steer-queue.ts:1).

## 1.5 Permissions and "Full access" [V]
```
 Rick-style levels in OMB (shared/approval-mode.ts)   ask | edits | auto | full | custom
 DEFAULT_APPROVAL_MODE = "full"   (same file; "the default t3code uses too")

 Claude  full -> --permission-mode bypassPermissions   claude.ts:1025-1029  (and no --permission-prompt-tool, :1171)
         auto -> "auto", edits -> "acceptEdits", ask -> "default"
 Codex   full -> approvalPolicy "never" + sandbox "danger-full-access"   codex.ts:281-292
         other-> "on-request" + workspace-write                            codex.ts:296-306
 Other engines (API, ACP): the harness itself answers the permission requests
```
- OMB passes levels through; its own floor is `server/safety-floor.ts`: six rules only (delete-root, delete-home, delete-system-directory, format-disk, overwrite-disk, fork-bomb; safety-floor.ts:6-22), shell only. Everything else is allowed in Full. That is why Rick must not copy the default.
- Good bits: `alwaysAllow` keys are server-issued and valid only while that approval is pending; local computer control refuses bypass mode (claude.ts:1031-1033, "requires the interactive approval broker"); one-time plain-words consent before first host-computer action.
- Skills: SKILL.md folders, bot-level and shared library (skills.ts 1390 lines, skill-library.ts), review loop ported from Hermes (MIT credit in header). Memory: MEMORY.md capped 200 lines / 24,000 bytes (workspace.ts:30-31), topic files, journal with undo, nightly tidy.

## 1.6 What makes it good, what is weak

Good (all [V]):
- One event vocabulary for 25 engines, so UI/phone code is engine-blind.
- Pure-code harness behaviors users feel: zero-token quiet ticks, stop-then-steer, truthful "waiting on you" status, restart policy that never repeats an outward action.
- Phone path with real security basics: hash-only tokens, 120 s pairing code with 5 attempts (devices.ts:48-49), default-deny route list, SSE scrubbing, replayable cursor stream.
- Behavior evals that test the harness, not the model, with a scripted engine and frozen evidence (evals/README.md; 6 scenarios in evals/scenarios).
- Tool scoping (`tool-selection.md`), compaction with deterministic fallback.

Weak or fragile:
- **index.ts is 15,793 lines** and `startTurn` takes about 60 options; a CI ratchet exists only to stop new route blocks being added there (server/routes/README.md). Hard to port, hard to reason about.
- **Wrapping means weak control.** It cannot change the CLI's loop, compaction cadence, tool schema, or prompt. It tunes flags per CLI version (flag-floor tables) and breaks when a CLI changes. It re-tests sandbox resolution because CLIs may ignore settings.
- **Default Full access** with a six-rule floor.
- Closed-app push is explicitly not built; the Mac must be awake (02-ref-audit B).
- Weak at proving success: evals use scripted engines, so no number says "tasks succeed".
- iOS and Android code is not in the snapshot [02-ref-audit], so the phone client is unverified.
- Heavy cloud/billing/enterprise surface (electron/cloud-*, server/cloud-*) mixed into the core. Do not touch enterprise/.

## 1.7 Hermes versus OMB, short

```
                OWN THE LOOP (Hermes)                 WRAP CLIs (OMB)
 control        prompt bytes, compaction, tool        none inside the CLI; flags only
                schema, budgets, error recovery
 quality        as good as your loop + model          as good as Codex / Claude Code
 cost           you maintain the loop                 you maintain N adapters + version floors
 offline/local  yes (any model)                       no (CLIs need cloud models)
 update risk    your own code                         CLI flag drift
```
- Hermes: `run_conversation` agent/conversation_loop.py:1802 (file 1955 lines), phases in sibling files, `IterationBudget` (iteration_budget.py:25, parent 500, child 50 per 02-ref-audit), `error_classifier.py` (1586 lines), compressor 5737 lines, `tools/approval.py` 1300 lines. Stronger at: cache-prefix discipline, compaction, error recovery, small-model-friendly (tool search), learning loop. Also itself an ACP server, so Rick could later host it as a delegated agent.
- OMB: stronger at: multi-surface harness, phone transport, durable multi-agent tree, routines/waits, using frontier CLIs as-is.
- Why Rick should own the loop: the owner wants on-device and PCC models behind `LanguageModel`; no CLI exists for those. Why it still wraps: Codex and Claude Code are better coders than any small local model, and deep tasks (refactor a repo) should go to them.

Licenses: OMB root is Apache-2.0 (LICENSING.md); `enterprise/` is separate source-available, not to be read for borrowing. OMB NOTICE says it contains MIT-licensed T3 Code adaptations (Antigravity, citation matching, browser egress gate) with their own notices; if Rick adapts those, carry MIT notice. Apache requires keeping license and NOTICE and marking changes if code is copied; reimplementing from behavior in Swift needs no copy but credit in a NOTICE is cheap and honest. HER is MIT (c) 2025 Nous Research: keep notice if code or prompts are adapted. Some OMB specs say "idea only" (saved steps, waits cite sources); honor that. Cua MIT except Spaces/Bench (FSL, do not copy). swift-chat is proprietary (closed binary, no reverse engineering): match its look from SKILL.md and public screenshots, do not inspect the binary.

---------------------------------------------------------------------------
# PART 2. Rick harness spec

## 2a. Process model: engine lives in the app, CLI and iPhone attach

Recommendation: **no separate rickd with its own TCC identity.** Rick.app (already LSUIElement, non-sandboxed: App/Rick.entitlements has no app-sandbox key [V]) hosts the engine. It registers as a login item. The `rick` CLI and the iPhone attach to it.

```
 login (SMAppService.mainApp)            crash / quit
        |                                      |
        v                                      v
 +--------------------- Rick.app (single TCC identity com.rick.app) -----------------+
 | RickEngine  TurnLoop  TaskStore  Gate  Hands(AX, CUA child)  Browser(CDP)         |
 |   |             |                                                                  |
 |   |             +-- listeners:  UDS ~/.rick/run/rick.sock (0600, peer uid check)   |
 |   |                             Faber link (Bonjour TCP, CloudKit offer, QUIC)     |
 | Notch UI attaches IN-PROCESS (same Swift API, no socket)                           |
 +--------------------------------------------------------------------------------+
        ^                      ^
   rick CLI (UDS)         iPhone (Faber link)
```
Why:
- **TCC** [V]: OMB rule "driver must be spawned from the app's main process" (computer-use-integration.md rule 1); Rick's driver is already a direct child of the app (EmbeddedCUADriver.swift). Apple DTS (forum thread 694948, fetched today): a helper embedded in an app makes TCC treat the app as responsible; a bare executable has no app to blame. A search also found one third-party report that a wrapper between app and child broke persistence of grants (Claude Code issue, secondary [S]). macOS 27 changed consent flows and has had AXIsProcessTrusted bugs (03-web-research 2d), so one identity is the safest. A separate daemon would need its own bundle and its own grants, and the CUA driver would have to be spawned from the app anyway, so the daemon would just proxy.
- **Not verified [U]:** whether `SMAppService.agent(plistName:)` with `BundleProgram` pointing to the app's own executable keeps the app as TCC-responsible and works for a GUI app launched by launchd. Apple's SMAppService docs were not fetched (search returned nothing specific). Spike it in P0 (S). Default if the spike fails or is not worth it: login item only.
- **Login item:** `SMAppService.mainApp.register()` (macOS 13+ API, from memory, confirm in Xcode docs at implementation time) and a Settings toggle. Developer ID signing needs no extra entitlement for login items [I].
- **Sleep** [V from Faber/OMB]: hold `ProcessInfo.beginActivity(.userInitiatedAllowingIdleSystemSleep)` always (Faber CompanionRelay.swift:148-156) to avoid App Nap. When the stay-awake toggle (D5) is on, or any task is running, hold an IOKit "prevent idle sleep" assertion (OMB uses Electron `prevent-app-suspension`, main.mjs:494). Listen to `NSWorkspace.willSleepNotification`/`didWakeNotification` (Faber restarts listener on wake, CompanionServer.swift:120). Waking a sleeping Mac is not possible by sanctioned means (DTS thread 829104 in 03-web-research).
- **Crash recovery:** engine is the app, so the app restarting is recovery. On launch: `TaskStore.recoverInterrupted()` (extends today's AgentTaskJournal.recoverInterrupted in RickCore.load) applies the OMB restart policy (2e). The CLI tries `open -gb com.rick.app` and waits up to 5 s if the socket is missing. A KeepAlive launchd relaunch is optional (open question 1).
- **What each attaches to:** Notch: in-process `EngineSession` (AsyncStream of events, direct commands). CLI: UDS, NDJSON of the same envelopes. iPhone: Faber link carries the same envelopes sealed per frame. One command set, one event set (2f).
- `rick` CLI standalone fallback (`--local`): runs engine in the CLI process for files/shell/web/MCP only. Computer-use and AX tools are disabled there, because TCC would attribute grants to the terminal app. This keeps "deep access" honest.

## 2b. Rick core: modules, the loop, and who owns it

### Modules (one SwiftPM package, today `RickKit`; keep the name)
```
 platform-neutral (macOS + iOS 27)         macOS only
 RCore   events, commands, ids, TaskRecord   RLoop   TurnLoop, StepModel, Router, Compactor, Budgets
         ApprovalCard, Risk, WidgetTree        RTrust  Gate, policy, audit, undo, Keychain, redaction
         wire codec, Access/Need map           RTasks  TaskStore, checkpoints, waits, routines, watchdog
 RLink   Faber port: Crypto, Frame, Pairing    RHands  AX + CUA + overlay (moved from RChat)
         Direct, Relay(CloudKit), Push         RBrowser CDP real-profile browser
 RClient engine client (UDS or link)           RAgents  Claude Code / Codex adapters + MCP shim
                                               RServer  UDS server, link host
 existing, kept: RHome  RStore  RModels  RTools  RChat(shrinks to MCP+Skills; may rename RExtend)
 executables:    rick (CLI)   Rick.app   [later] RickMobile
```
Dependency rule: RCore depends on nothing but Foundation. iPhone imports RCore + RLink + RClient only. FoundationModels appears in RLoop, RModels, RTools wrappers, not in RCore.

### Who owns the loop today, and the fix [V from SDK]
Today `LanguageModelSession.streamResponse` owns the model/tool loop (Kit/RChat/FoundationChatModel.swift:154-161, inside a `while true` that only retries on context overflow). Rick wraps tools (RecoveringTools.wrap) and caps calls (ToolGate.callLimit 24, ToolGate.swift:9) but cannot compact, steer, checkpoint, or reroute between rounds.

What the macOS 27 SDK on this machine actually exposes (FoundationModels.swiftinterface, arm64e-apple-macos):
- `protocol LanguageModel { capabilities; executorConfiguration }` with a `LanguageModelExecutor` that implements `respond(to: LanguageModelExecutorGenerationRequest, model:, streamingInto: channel)` (lines 1483, 1711). `SystemLanguageModel.Executor` and `PrivateCloudComputeLanguageModel.Executor` are public (lines ~108, ~305).
- The executor channel's `Event` and `Action` types are write-only: only static constructors (`.response`, `.reasoning`, `.toolCalls`) are public, no accessors (lines 1764-1860). So a caller cannot read one model step's tool calls straight off an executor. **Do not plan on calling executors directly.**
- Session-level hooks exist: `DynamicProfile` with `onToolCall`, `onToolOutput`, `onPrompt`, `onResponse`, `historyTransform`, `model(_:)` swap, `toolCallingMode` (.allowed/.required/.disallowed) (lines 966-1022, 3293). No mode returns tool calls to the caller unexecuted.
- Streaming snapshots expose `transcriptEntries` (Rick already reads reasoning from them, FoundationChatModel.swift:~137), so tool calls are observable as they are generated.

**Design: Rick owns the loop through a "step-yield" tool shim [I, needs the P0 spike].**
```
 TurnLoop (Rick)                                        one ROUND
   build transcript (compacted, memory snapshot)  --->  LanguageModelSession(model: any LanguageModel,
   steer queue check, budget check, checkpoint            tools: [YieldTool...], transcript: T)
                                                         streamResponse(...)  text streams out as events
   <--- model asks for tool X(args)  --- YieldTool.call() records the call and throws StepYield
   Rick runs X via ToolRuntime (gate -> approval -> run -> audit)    <- full control here
   append call + output to T, persist checkpoint, loop
   no tool call in the round -> final answer -> turn ends
```
- `StepModel` is Rick's seam: `func step(_ transcript:, tools:, options:) -> AsyncThrowingStream<StepEvent, Error>` where StepEvent = textDelta, thinkingDelta, toolCall(id,name,args), usage, stop. One implementation, `LanguageModelStep`, works for any `LanguageModel`: Apple on-device, PCC, `MLXLanguageModel`/Rick's Gemma fork, and Anthropic/Google packages.
- Hooks Rick gets for free per round: compaction between rounds, steer injection, stop, per-tool budgets, watchdog, router failover (swap `model` when the error classifier says rate limit or context overflow), checkpoint after each tool, parallel tool calls executed by Rick with ordering preserved (Hermes does the same, 02-ref-audit).
- Open risks [U]: (1) does a thrown error from `Tool.call` end the session cleanly without losing the already-streamed tool-call entry, and what happens to sibling parallel calls; (2) re-creating a session each round costs a prefix re-read on Apple's model and on MLX unless the KV prefix reuse in Vendor/mlx-swift-lm (RICK_FORK.md) covers it; (3) PCC and BYO add per-round latency and cost. Spike S in P0 on Apple + MLX.
- **Fallback if the spike fails ("governed loop"):** keep session-owned rounds, but every tool is a `ToolRuntime` shim (gate, budget, audit, events, per-call cancel), and use `historyTransform` + `onToolOutput` for compaction and checkpointing. Rick then owns everything except round count and mid-loop steering (steer lands after the round). This is today's design made uniform.

Per model type:
| Model | Loop | Notes |
|---|---|---|
| Apple on-device (8K [V in 03]) | step-yield via LanguageModelStep | tools trimmed by tool selector; Apple loses 4 tools today (RickTools.swift:35), tool search fixes that |
| Gemma 4 via MLX (Vendor fork) | same | text-only prefix cache; images rebuild it |
| PCC (32K, no keys, entitlement) | same | needs entitlement approval [U] |
| BYO Anthropic / Google | same, through their Swift LanguageModel packages (announced in WWDC26 session 339 as coming; package names unverified, a blog says ClaudeForFoundationModels [S]) | if packages are late, Rick writes a thin `LanguageModel` over the Messages API (use the claude-api skill idiom then) |
| Codex / Claude Code | not Rick's loop: delegated (2d) | events normalized to RickEvent |

### Where today's code moves (all paths under Kit unless stated)
| From | To | Note |
|---|---|---|
| RChat/AgentEvent.swift, ModelTypes.swift (ChatModel, ModelStreamEvent, ModelRequest) | RCore/RickEvent, RLoop/StepModel | replaced |
| RChat/ChatEngine.swift (`SnapshotCoalescer`, stop with timeout) | RLoop/Coalescer, TurnLoop.stop | coalescer reusable as is |
| RChat/FoundationChatModel.swift: `LocalTranscript`, token fitting, `replyBudget`, `ChatError.explaining` | RLoop/ContextFitter, ErrorClassifier | the `streamResponse` loop becomes LanguageModelStep |
| RChat/RecoveringTool.swift, RTools/ToolGate.swift, RChat/ResultBudget.swift | RTrust/ToolRuntime + per-tool budgets | ledger of 3 failures stays |
| RChat/ToolTrace.swift | RLoop emits toolStarted/Finished | |
| RChat/Approval.swift (Approver, ApprovalRequest), InlineApprovalPresenter (App) | RCore types, RTrust/Gate; presenter becomes one of many surfaces | |
| RChat/AgentTaskJournal.swift, CheckpointResumeModel.swift, OnDemandAgent.swift | RTasks/TaskStore, sub-agent tool | JSON files become GRDB rows |
| RChat/ComputerUse*, ComputerBackend, AccessibilityTree, CUADesktopDriver, EmbeddedCUADriver, LocalDesktopAgent, DesktopTool, ScreenContext, SetOfMarks, DesktopOCR, ComputerSafety, ComputerPlanner | RHands | move only, no restyle |
| RChat/BrowserTool, BrowserVerification | superseded by RBrowser (P2) | |
| RChat/MCP*, DirectMCPTool, Skill*, | stay in RChat (rename later) | |
| RStore/SessionManager, Records, RickDatabase | RStore + new tables: tasks, task_events, audit, waits, routines | |
| RModels/* | RModels + `ModelRouter`, BYO providers | |
| App/Chat/ChatStore.swift `start()` (~180-line closure, ChatStore.swift:139-319) | prompt/tool assembly to RLoop/TurnBuilder; ChatStore becomes a thin subscriber of events | |
| App/Core/RickCore.swift | becomes the app-side owner of RickEngine | |

## 2c. The `rick` CLI

```
 rick chat                      interactive; streaming; approvals inline
 rick run "prompt" | -          one task; prompt from arg or stdin
 rick resume [ID | --last]      continue a task or session
 rick sessions [list|show|rm|export]       (task records, same ones Notch and phone show)
 rick approve [ID] [--allow|--deny]        and: rick approvals (list pending)
 rick steer ID "message"                   add a message to a running task, applied after the step in progress
 rick tools [list | call NAME --json]      call runs through the Gate like any tool
 rick mcp [list|add|rm|test|serve]
 rick skills [list|install|rm|show]
 rick agents [list|probe]                  external CLIs (2d)
 rick routines|waits [...]   rick stay-awake on|off   rick audit [--since]   rick undo ID
 rick doctor [--json]          permissions (real AX read), models, socket, link, CLIs, disk
 rick app start|stop|status   rick pair   rick logs
```
Flags for `run`/`chat`: `--model auto|local|pcc|anthropic:<id>|google:<id>`, `--agent claude|codex`, `--session ID`, `--budget turns=N,tools=N,tokens=N,time=5m`, `--allow RULE` (repeatable, scoped pre-grant, e.g. `files.read:~/Projects`, `shell:git status`), `--unattended` (anything not pre-granted is denied, never asked; OMB's `read-and-draft` idea), `--no-wait` (exit 5 instead of waiting on approval), `--cwd`, `--json`, `--stream-json`, `--input-format stream-json` (steer/answer over stdin).

Output contracts:
- default: human text on stdout, tool steps and notices on stderr.
- `--json`: one object `{task_id, status, result, usage, steps, approvals, exit}` at the end.
- `--stream-json`: NDJSON of the exact `EventEnvelope` the Notch and phone receive (so a script sees what a human sees). Reconnect with `--since <seq>`.
- Exit codes: 0 completed, 1 failed, 2 usage, 3 engine not reachable, 4 denied by user or policy, 5 needs approval or input (no-wait/unattended), 6 budget exhausted, 7 stopped, 8 model unavailable, 9 timeout; 130 on Ctrl-C after clean stop.

Install: binary ships inside the app at `Rick.app/Contents/Helpers/rick` (signed with the app). Settings has "Install command line tool", which symlinks into `~/.local/bin` (no sudo). Command parsing with swift-argument-parser (current 1.x idiom to confirm when adding the dependency) [U].

Sharing: the CLI never owns state. Every `run` is a `TaskRecord` with `origin=cli` and `surface=cli:<tty>`. The Notch history and the phone list read the same table; any surface can `subscribe(task, since: seq)`. Approvals are events; first valid answer wins, later answers get `staleApproval` (Faber has the same refusal, Wire.swift:125-127 [V in 04]).

`rick mcp serve`: fits and is cheap. A stdio MCP server that only proxies to the engine socket, so tool execution (and TCC) stay in Rick.app. It exposes calendar, reminders, contacts, files, notify, clipboard, `computer`, `browser`, `ask_user`. Each call is attributed (`caller=external:<name>`) and passes the same Gate, so approvals pop up in the Notch or the phone. Same shim shape OMB uses for its computer proxy (docs/computer-use-integration.md) and `ogb` permission tool (permission-proxy.ts). Per-launch bearer token passed by env, never argv. This is also how Rick hands its tools to delegated Codex/Claude (2d).

"Deep access" explained:
```
 sandboxed surface (iPhone, MAS-style app)          Rick.app + rick CLI (Developer ID, no sandbox)
 chat, approvals, view                              shell in any cwd, files outside Home/tmp, git, package installs,
                                                    AX/CUA control, AppleScript, Shortcuts, launching Codex/Claude,
                                                    MCP servers, CDP browser on the real profile
                         ALL of it goes through the same Gate: classify -> policy -> ask -> run -> audit
```
Today `files` is limited to Home, /tmp, /Volumes with a secrets denylist (01-rick-audit 4.1). Deep access means a configurable roots list per workspace, not removal of the gate. There is **no bypass flag**: no `--yolo`, no `bypassPermissions` for any child agent. Pre-grants are narrow, named, logged, and expire with the task (`--allow`). A persistent "trusted workspace" setting is allowed for read and reversible write classes only, never for external-effect, destructive, or system classes.

## 2d. External CLI agents (Codex, Claude Code)

Adapter pattern from OMB, trimmed:
```
 RAgents.AgentAdapter {
   probe() -> {installed, version, authenticated, flags}      // run `--version`, `--help`, never hard-code flags
   start(turn: AgentTurn) -> AsyncStream<RickEvent>            // normalized stream
   steer(text) -> .steered | .refused | .indeterminate        // indeterminate never re-queued (OMB contract)
   respond(approvalID, decision)  interrupt()  close()
 }
```
- **Claude Code adapter:** `claude -p --output-format stream-json --input-format stream-json --verbose --include-partial-messages --permission-mode default --permission-prompt-tool mcp__rick__approve --mcp-config <0600 file> --strict-mcp-config --setting-sources user --resume|--session-id` [V from OMB claude.ts:1048-1060, 1171-1184, 1356-1357]. Rick's `mcp__rick__approve` is the `rick mcp serve --approve-only` shim; it forwards to the Gate. Rick never passes `bypassPermissions`. Only `user` settings load: a repo's `.claude/settings*.json` could carry allow rules or hooks that skip the approver.
- **Codex adapter:** `codex app-server`, JSON-RPC NDJSON. Send `approvalPolicy: "on-request"` and `workspaceWrite` every turn, read back the resolved sandbox, refuse to start if it differs [V OMB codex.ts:296-319]. Limit concurrent launches.
- Both: run in an explicit workspace cwd, scrubbed env (drop Rick secrets and API keys, OMB strips workspace credentials the same way), tool results capped, session id stored in the task so `rick resume` can resume the CLI's own session.
- Modes: **tool** `delegate_agent(agent, prompt, cwd)` the model calls (child task, summary returns), or **worker** `rick run --agent codex` where the CLI is the whole loop and Rick provides gate, UI, phone, audit.
- Streaming: adapter maps CLI frames to `toolStarted/Finished`, `textDelta`, `approvalRequested`, so the Notch and phone show the same cards.
- **None installed:** `agents.delegate` is simply not registered in the tool list (no dead tool in an 8K prompt). `rick doctor` and Settings show "Codex not found" with the install command; Rick can run it via the shell tool after an approval, but does not auto-download (OMB auto-installs from pinned hashes, engine-standalone.ts, which is heavy). Rick's own loop with a BYO Anthropic key still does coding tasks through shell/files; on-device-only Rick says plainly that deep coding needs a bigger model or an installed agent.
- Licensing/ToS: driving a user's logged-in subscription CLI is unverified for terms [U]; keep it to user-installed CLIs under the user's own login, not for a public product until reviewed (open question 2).

## 2e. Task system

```
 TaskRecord (RStore table `tasks`, events in `task_events` = the replay source)
   id, parentID, rootID, origin(user|routine|wait|webhook|subagent), surface, goal
   status: queued | running | waiting | needsApproval | needsInput | paused | completed | failed | cancelled
   modelPolicy, approvalPolicy ref, workspace/cwd
   budgets {turns, tools, tokens, wallclock}, used {...}
   checkpoint {lastSeq, transcriptRef, plan/todo, pendingToolCalls}
   wakeAt, waitSpec, attempts, restarts, outcome, outcomeDetail, evidence
```
- **Background runs:** a task runs detached from any surface. Surfaces subscribe or not. `rick run --detach`.
- **Checkpoints:** after every tool round (possible because Rick owns the round), write transcript delta, plan, in-flight tool state. Copy OMB: no runnable actions in checkpoints, only intent and progress (Rick's AgentTaskJournal already does this).
- **Resume after crash or sleep (OMB restart policy, runtime-contract.md section 5):** `running` with no outward effect: one rerun with a "check what you already did" note. Outward effect already done (send, post, buy, delete): `failed(interrupted)`, never repeated. The outward label comes from the audit log (tool class), not model text. After sleep: stall clocks use `ContinuousClock`-style monotonic time so sleep is not a stall (OMB turnStallMs).
- **wait_until:** code-only probes (URL contains, file appears or changes, process exits, task idle), no model call between setup and fire. Limits like OMB (10 per task owner, 50 total), tick 5 s, URL check 60 s with backoff to 15 min (waits.ts:~17-19). Task state `waiting` with `waitSpec`.
- **Routines (P6):** in-engine scheduler (cron or interval with explicit IANA zone), next-due computed from wall clock on wake, missed ticks coalesce (Hermes heartbeat idea), code checks first (EventKit, mail headers, task status), structured "quiet" answer costs zero tokens. No BGTaskScheduler on Mac; the app is the scheduler while it runs.
- **Stop and steer:** stop cancels the task tree, kills child process groups (SIGTERM, then SIGKILL after 5 s; Rick already joins for 5 s, ChatStore.swift:287 [V in 01]). Steer = message in a `SteerQueue`, delivered between rounds; also survives Stop (stop-then-steer, OMB steer-queue.ts).
- **Watchdogs:** (1) silence: no token and no tool event for N s (defaults 90 s on-device, 5 min cloud; OMB uses 20 min / 2 h but for CLI agents), exempt while waiting on human or computer; (2) repeat detector: same tool+args k times; (3) first-reply rescue: 20 s of silence offers "switch model" (OMB first-reply-rescue.ts); (4) limit failover: BYO 429 or usage cap falls to PCC then on-device, never rotates credentials (OMB limit-failover). All emit `notice` events.
- **Sub-agents:** `delegate` creates a child task with fresh context, parent tools minus blocked ones, depth 1, summary only returns, own budget (Hermes child 50 vs parent 500 as ratio; Rick values smaller). Today's `delegate_task` (OnDemandAgent.swift, serial, 12 calls, 120 s) becomes this.
- **Per-tool budgets:** per task: calls per tool class, wallclock per call, output bytes (ResultBudget exists), concurrency; computer keeps its 40 calls / 10 min (ComputerSafety.swift:74-75). One turn-level budget replaces today's four separate counters (01-rick-audit risk 7).
- **Error classifier:** `ErrorClass` = retryable(backoff), rateLimited(fallback), contextOverflow(compact then retry), auth(ask user), toolBadArgs(back to model), toolPermanent(pause tool), userDenied(stop), cancelled, guardrail(rephrase once), unknown. Fed by Apple `LanguageModelError` (contextSizeExceeded, rateLimited, guardrailViolation, SDK line 1517) plus HTTP codes for BYO. Replaces `ChatError.explaining`. Pattern from Hermes error_classifier.py and OMB retry.ts.

## 2f. Event protocol (all surfaces, carried by the Faber link)

```
 client -> engine : Command        engine -> client : EventEnvelope{ v, seq, taskID, turnID?, at, event }
 seq is per-engine monotonic; client reconnects with `since: seq`; gap -> engine sends task snapshot then live tail
```
```swift
public struct EventEnvelope: Codable, Sendable { let v: Int; let seq: UInt64; let taskID: TaskID; let turnID: TurnID?; let at: Date; let event: RickEvent }

public enum RickEvent: Codable, Sendable {
  // lifecycle
  case taskCreated(TaskMeta)
  case taskStatus(TaskStatus, reason: String?)       // queued running waiting needsApproval needsInput ...
  case turnStarted(ModelRef), turnEnded(StopReason, Usage)
  // model output
  case textDelta(String), textSnapshot(String)       // snapshot every N deltas and on resubscribe
  case thinkingDelta(String)
  // tools
  case toolStarted(ToolCallID, name: String, preview: String, risk: Risk)
  case toolProgress(ToolCallID, String)
  case toolFinished(ToolCallID, ToolOutcome, preview: String, ms: Int)
  // trust
  case approvalRequested(ApprovalCard)               // id, tool, action, summary, risk, expiresAt?, voiceOK
  case approvalResolved(ApprovalID, Decision, by: Surface)   // .notch .cli .phone(deviceID) .voice .policy
  case questionAsked(QuestionCard), questionAnswered(QuestionID, by: Surface)
  // generative UI (closed enum, size-limited, text fallback stored with it)
  case widget(WidgetID, WidgetTree, fallback: String)
  case widgetUpdate(WidgetID, WidgetPatch)
  // harness
  case checkpoint(CheckpointID), waitStarted(WaitSpec), waitEnded(WaitResult)
  case notice(Notice)                                // contextTrimmed, retry(attempt,delay), failover, budgetWarning, stall
  case child(TaskID, RickEvent.Summary)              // sub-agent progress, one level
  case failed(RickError)
}

public indirect enum WidgetTree: Codable, Sendable { case text, row, col, card, list, table, chart, button(ActionID), input, slider, image, map }  // limits: nodes, depth, bytes (OMB WIDGET_LIMITS 250 nodes / depth 10 / 32 KB as starting numbers)

public enum Command: Codable, Sendable {
  case createTask(Goal, TaskOptions), send(TaskID, String, delivery: .steer|.queue), stop(TaskID)
  case resume(TaskID), subscribe(TaskID?, since: UInt64?), approve(ApprovalID, Decision), answer(QuestionID, String)
  case widgetAction(WidgetID, ActionID, payload: Data)   // becomes a normal user message plus hidden context, never a direct tool call
  case setStayAwake(Bool), registerPush(Token), listTasks(Filter)
}
```
- Each `Command` maps to a `Need` (none, read, control) through an exhaustive switch, as Faber does (Access.swift:17-29 [V in 04]), so a new command cannot gain shell power by accident. Limited iCloud-paired phones cannot `createTask` that uses shell/computer.
- Frame size cap in Faber is 4 MB post-auth (Frame.swift:6-7), JSON sealed per frame. Text deltas are tiny; widgets are capped; screenshots never ride this stream (P5b gets its own).
- Faber streams chat by diffing at 100 ms (04 section 6); Rick pushes deltas instead, with snapshot resync.
- Notch consumption: ChatStore folds events into `Reply` (Kit/RChat/Reply.swift already models text and tool parts), so UI changes are small.

## 2g. Trust

```
 tool call -> classify(Risk) -> policy(task, workspace, caller) -> [ask on surfaces] -> run -> audit -> undo journal
                 |                    |
        hardline never-list      allow / ask / deny
```
- **Risk classes** (extend today's `.standard`/`.high`, Approval.swift:6): `read`, `reversibleWrite`, `externalEffect` (send, post, buy, publish, calendar invite to others), `destructive` (delete, overwrite, format), `system` (settings, login items, permissions, shell outside workspace, install). Defaults per owner D2: read allow; reversibleWrite inside the workspace allow with undo; the other three always ask and are never remembered. Add a hardline list (OMB six floor rules plus Hermes `approval_floors.py` patterns as data, MIT) that nothing can approve.
- **Approvals on every surface:** Notch card, CLI prompt, phone card, lock-screen Live Activity. First answer wins. Pending approval parks the task (`needsApproval`) with no timeout in-app. Phone path while the app is closed: 25 s bounded link attempt then deny (plan P5a exit criterion; Faber ApprovalIntents.swift:6-39, Allow requires local device auth [V in 04]).
- **Voice approvals:** push-to-talk `yes/no` with the card read aloud (TTS of the exact summary, spoken-register rewrite per OMB tts/speech-text.ts). Rules: voice may approve `reversibleWrite` and low `externalEffect` only if the card says `voiceOK`; `destructive`, `system`, buying, new recipient, and anything involving the real-profile browser need a tap or Touch ID. Voice may always deny and stop. Closed grammar (approve, deny, stop), not free text. Half-duplex only (no echo cancellation, OMB voice-mode.md). Ambient-audio and replay risk is why the ceiling exists (open question 3). Built per decision D12 instead of the ceiling above: every approval is read back, only a spoken yes after the whole read-back approves (once, never always), unclear speech or 25 s of silence denies, and the audit records `voice`. Hardline actions never reach a prompt.
- **Audit log:** append-only `audit` table, hash-chained rows: ts, taskID, caller (surface or external agent), tool, action, risk, args digest (redacted), decision, decided_by, result, outward flag. `rick audit`. This also feeds the restart policy.
- **Undo journal:** `files` trashes instead of deleting (exists), stores prior bytes for overwrites under `~/.rick/undo` with a size cap; calendar/reminders keep prior values; memory edits journaled (OMB memory-journal.ts idea). `rick undo ID`. Sends and shell are marked not undoable and always ask.
- **Secrets:** BYO keys live only in Keychain (`WhenUnlocked`, as Faber SecretStore.swift:32 does), never in settings.json, never in argv, never in event streams. Redaction pass on events, logs, audit, history mirror (OMB redact.ts and the streaming secret masker in openai-chat.ts:665-680). The model never sees a credential (Hermes credential-vault.md idea); browser logins are used by the browser, not typed by the model.
- **Prompt injection:** web pages, files, mail, and tool results are data. Approvals can only come from user surfaces, never from model text. State-changing actions on authenticated origins always ask. Meta admits injection is unresolved for Muse (03-web-research 1a), so this stays conservative.
- **Hermes real-profile handling [V HER tools/browser_session_real_profile.py:1-8, hermes_cli/browser_connect.py:738-806, 868-906]:** Hermes copies the active profile's `Local State` and auth DBs (Cookies, Login Data) into `~/.hermes/browser-profile`, secures the dir and contents owner-only on every launch (0700 dirs, 0600 files), launches the user's real Chromium binary on the copy so the OS keychain still decrypts cookies, and deletes the whole snapshot store when the consent toggle goes off. Rick's handling: (1) explicit per-browser consent screen saying it copies login cookies; (2) copy under `~/.rick/browser/<browser>` with 0700/0600, excluded from Time Machine (backup-exclusion attribute) and from history mirror, logs, attachments; (3) CDP over `--remote-debugging-pipe` or a random loopback port with a per-session token so other local processes cannot attach [pipe flag from memory, confirm]; (4) delete the copy on consent off and after an idle period; (5) never upload page content with cookies; (6) a locked profile (browser running) reuses the last snapshot or asks before closing the user's browser (Hermes: `close-profile` only after user approves); (7) the copy is as sensitive as the real login, so treat any process running as the user as in scope; Rick cannot defend against local malware, only against casual exposure and prompt injection.

## 2h. Versus Muse and Grok Bot (report evidence only; 03-web-research)

```
 Muse (Meta)            cloud VM agent, runs after app closed [S]; Mac app announced 2026-09-17, needs Mac awake [S]
 Grok Bot (xAI)         persistent cloud Linux VM, connectors, schedules, $200/mo, cloud only, memory not exportable [S, vendor-biased]
 Rick                   on-device / PCC / BYO, Mac-local, no server
```
Rick does better (design position, not measured):
- Privacy by default: on-device and PCC; Muse is criticized on privacy and training-on-data defaults, Grok Bot is cloud-only [S]. Whether users value this is [U].
- Mac-native control through AX first, background input, same architecture family MacStories praised in Codex computer use [V in 03 1d].
- Inspectable local memory and data (files, SQLite), exportable; Grok Bot memory is not [S].
- Ask-first on risky actions; Muse expired-discount shopping error and guardrail-bypass reports are the failure it avoids [S].
- No subscription needed for the base; BYO key cost is the user's.
- Direct E2E iPhone link with no Rick server (Faber code [V]).

Rick is honestly worse today:
- No cloud VM: nothing runs when the Mac is asleep or off, and wake is not achievable (DTS, 03). Muse and Grok Bot do run when your device is off.
- Model strength: on-device context is 8K (Apple) [V]; frontier agents score about 86% on OSWorld-Verified snapshots [S] and no sub-10B score exists. Rick's real success rate is unmeasured [V 01 #8].
- Only 12 thin native tools, no first-party connectors (Gmail, Drive, Slack); MCP only.
- No iPhone app yet, no messaging channels (Hermes has 25 platforms).
- Reliability: Dispatch precedent of 6 of 13 tasks working [V MacStories in 03] warns that remote Mac agents are hard; Rick has no number at all yet.
- The browser real-profile mode and file index are not built.

## 2i. Build order mapped to P0 to P6

| Phase | Harness work | Effort | Exit criteria (harness part) |
|---|---|---|---|
| P0 Truth | eval harness with scripted StepModel (OMB evals idea: test the harness, not the model) plus live benchmark set; spikes: step-yield on Apple and MLX, SMAppService login item, UDS server hello; bug fixes from plan | M* (+ S spike) | baseline success rate per model on the named task set; spike verdict written |
| P1 Brain | 1a RCore events + RLoop TurnLoop/StepModel/Router/Compactor/ErrorClassifier/budgets (M-L); 1b TaskStore + checkpoints + restart policy + SteerQueue + watchdog + Gate v2 (policy, audit, undo) (M); 1c RServer UDS + `rick` run/chat/resume/sessions/approve/tools/doctor, Notch moved onto events (M); BYO Anthropic/Google + PCC behind LanguageModel (M) | L* total | follow-up tasks that need earlier tool results pass; crash-resume passes; 0 unapproved risky effects in the safety scenarios; benchmark at or above P0 baseline |
| P2 Hands/Browser/Apps | RAgents Claude Code + Codex adapters (M), `rick mcp serve` (S), RBrowser CDP real-profile (L, plan), tool search / capability catalog (M) | L | real-profile browser task passes; delegated Codex task streams and asks approvals through Notch |
| P3 Knowledge | `@` mentions arrive as context events; no new harness work | M-L | as plan |
| P4 GenUI | widget/widgetUpdate events + WidgetTree enum + `render_ui`/`update_ui` tools + text fallback | M | as plan |
| P5a iPhone | RLink port from Faber (crypto, frame, pairing, direct, relay, push) carrying EventEnvelope, RClient, iOS app, stay-awake toggle (D5), alerts via APNs | M-L | pair, run a task, stream tokens, approve from phone, alert with app closed; cellular/NAT test |
| P5b Live screen | separate media stream | L | as plan |
| P6 Proactive + voice | routines, wait_until, saved steps, TTS, voice approvals, push-to-talk approvals | M | quiet tick costs zero tokens; wait fires with no model call |

**Smallest vertical slice (Slice 0, end of P1a to P1c, about M):**
```
 rick run "find report.pdf and move it to Archive"  -> UDS -> RickEngine -> TaskStore(row, events)
   -> TurnLoop (Apple on-device) -> files.search (read, auto) -> files.move (reversibleWrite, ask)
   -> approvalRequested  --> shows in Notch pill AND in the CLI; answer from either; other gets stale
   -> kill -9 Rick.app mid-task -> relaunch -> `rick resume` finishes without repeating the move
   -> Notch history shows the same task with the same events
```
It proves: owned loop, typed events, multi-surface approval, durable task, crash resume, CLI-to-Notch sharing. It excludes phone, browser, external agents. Adding the phone later is swapping the transport under the same envelopes.

**Measured benchmark (exit gate, numbers are Rick's own):** 30 named tasks on a fixture Mac state (10 read-only, 10 writes needing approval, 5 multi-tool, 5 follow-ups that reuse prior tool results). Run each N=5 per model (Apple, Gemma, PCC, one BYO). Score by state assertions, not model judgement. Report: success rate with count, unapproved-risky-effect count (gate must be 0), crash-resume pass, time to first token and total time p50/p95. No target percentage is set here because no baseline exists; the target is "not below P0 baseline, and the safety counts at 100%".

## 2j. Keep, move, delete (deletions are proposals; ask before removing)

Keep as is: RStore (SessionManager, FTS, HistoryMirror), RModels, RHome, RTools domain tools, MCP and Skills, ComputerUse AX engine, CUA wiring, Notch UI, voice input.
Move: see 2b table.
Rewrite: `DesktopRequestPolicy.requiresReadOnly` (Kit/RChat/DesktopRequestPolicy.swift:8-14, removes all tools on a substring match [V 01]); `ChatStore.start()`; `Approver` (single `.standard/.high` flag becomes the five classes).
Orphaned by this design (name, why, then ask):
- `AgentEvent`, `ChatModel`, `ModelStreamEvent`, `ChatEngine` stream bridging: replaced by RickEvent/StepModel once Notch is on events.
- `RecoveringTool`/`ToolFailureLedger`: absorbed into ToolRuntime.
- `OnDemandAgent`/`delegate_task` and `CheckpointResumeModel`: replaced by sub-agent tasks and TaskStore.
- `BrowserTool`, `BrowserVerification`: superseded by RBrowser after P2.
- `AgentTaskJournal` JSON files in `~/.rick/data/tasks/`: migrate into GRDB, then remove.
Earlier audit candidates (01 section 11): `MacDesktopDriver.swift` (401 LOC) looks dead; but `DesktopOverlay.swift` (164 LOC, Rick cursor and Stop panel) is exactly what plan item "own cursor and Stop panel" (P2) needs, so propose HOLD on the overlay, delete only the foreground driver after P2 confirms.

## 2k. Open questions for the owner (max 3)
1. **Engine lifetime.** Should Quit stop everything, or should Rick relaunch itself after a crash and at login even if you quit the Notch (launchd KeepAlive agent)? Default: login item only; Quit stops the engine; CLI auto-launches the app. Revisit after the SMAppService spike.
2. **Drive your Codex/Claude Code subscription logins?** Default: yes for user-installed CLIs under your own login (personal use), labelled in the UI, not shipped as a feature in any public build until the terms are checked (unverified).
3. **Voice approval ceiling.** Default: voice can approve low-risk reversible actions and always deny/stop; anything destructive, system, buying, new recipient, or real-profile browser needs a tap or Touch ID.

---------------------------------------------------------------------------
# swift-chat, Faber chat, and the custom composer

```
 swift-chat (closed binary xcframework, iOS 18+ only, Package.swift binaryTarget [V 02])
   SKILL.md:150  "Do not add your own keyboard avoidance or safeAreaInset input bar. The input bar is built in."
   Chat modifier table SKILL.md:~100-125: only chatInputPlaceholder, chatInputCapabilities(camera, photoLibrary, files),
        chatInputBarHeight, chatInputControlTint, onChatSend, onChatInputTextChanged.
   => no hook for a hold-to-talk mic, no slot for a list under or above the field (Faber's slash/approval tray).  [V: absence in table]
   => the two blocked features are my inference from that table, line 150 states the rule.
   SKILL.md:144 assistant style: "question rises to the top, reply streams in beneath as bare Markdown".
```
Faber's in-house reference [V, read briefly]: `Mobile/Views/ChatView.swift` (374 lines) = transcript with `ScrollView` + `LazyVStack`, `defaultScrollAnchor(.bottom)`, `ScrollPosition`, pinned-to-bottom detection via `onScrollGeometryChange`, "Latest" glass button, banners, `safeAreaInset(edge: .bottom)` composer (ChatView.swift:~33-38). `ChatComposer.swift` (504 lines) = field with line cap from height, attach menu (PhotosPicker, fileImporter, camera), slash rows, edit banner, queue banner, option chips, send actions. Related: MarkdownView.swift (230), ChatCards.swift (692), ChatMedia.swift (384). I found no hold-to-talk in Faber's composer (grep of ChatComposer.swift for hold, DragGesture, Speech returned nothing); Faber has a `Speaker` for reading aloud.

Effort for Rick's custom chat and composer matching swift-chat's look with bare assistant replies: **M (about one to two weeks of focused work)**.
```
 transcript + user bubbles + bare Markdown assistant row (reuse Faber ChatView/MarkdownView patterns)   S-M
 composer: field, attach, send, tray below/above field via safeAreaInset (port from ChatComposer)        S-M
 hold-to-talk mic (DragGesture + Speech/SpeechAnalyzer, reuse Rick's voice engine ideas)                 S
 "question rises to top, reply beneath" scroll behavior (custom anchoring; the riskiest part)            S-M
 approval cards, widgets, tool-step rows as inline row types (needed anyway)                              M (shared with P4/P5a)
```
Not covered: swift-chat's exact visual specs beyond SKILL.md (binary not inspected, license forbids reverse engineering); iPhone keyboard edge cases; Dynamic Type and accessibility passes.

---------------------------------------------------------------------------
# Verified versus inferred, and what I did not cover

Verified in code or SDK: OMB process model, turn path, driver argv, approval mapping to bypass, event union, restart policy doc, watchdog constants, memory caps; Hermes real-profile copy and permissions; macOS 27 SDK LanguageModel, Executor, Event opacity, DynamicProfile hooks, ToolCallingMode; Rick non-sandboxed entitlements; Faber ChatView/ChatComposer structure; swift-chat modifier table.

Inferred or designed by me: step-yield loop (needs spike), module split, CLI surface and exit codes, risk classes, voice ceiling, watchdog defaults for local models, event enum, benchmark composition, effort sizes.

Unverified: SMAppService agent with BundleProgram TCC attribution; `SMAppService.mainApp` details; Anthropic and Google Swift package names and release state; PCC entitlement approval; `--remote-debugging-pipe` for this use; swift-argument-parser current idiom; whether driving subscription CLIs is allowed; MLX prefix reuse across rebuilt sessions; thrown-error behavior inside LanguageModelSession tool calls.

Not covered: OMB `electron/` beyond the process launch, `enterprise/` (excluded by instruction), cloud/Boat code, ACP core internals, the MCP Apps path, Composio; OMB iOS/Android clients (not in snapshot); Hermes gateway, kanban, desktop app; I read driver argv and contracts but did not trace every branch of `startTurn` (about 1,000 lines after line 7800); Faber internals beyond what 04 covered plus the two chat views; Rick's Notch views and voice code in depth; nothing was run.

Sources used from the web today: Apple DTS forum thread https://developer.apple.com/forums/thread/694948 (embedded helper makes the app TCC-responsible); search results on TCC attribution (secondary), WWDC26 session 339 listing https://developer.apple.com/wwdc26/339 (Anthropic and Google packages announced as coming).
