# Rick

Rick is a native macOS 27+ notch chat app. It supports Apple's on-device `SystemLanguageModel` and Gemma models through MLX. All inference runs on this Mac through the Foundation Models framework, with no cloud model adapter, API key field, provider account, or fallback to a hosted model.

## Requirements and launch

Open `dist/Rick.app`. Hover over or click the notch, or choose **Open Rick** from the **Rick** menu. Displays without a physical notch get a compact notch at the top center.

On **external displays in native fullscreen**, the resting notch reduces to a neutral **48 × 6-point glass handle**. Compact mode requires both macOS's system fullscreen presentation flag and full-height window coverage of that display (including split fullscreen layouts); an ordinary overlapping or maximized desktop window is not enough. Built-in displays, including models without a physical notch, retain the normal notch. Normal open/close transitions keep the original fixed hosting window for unclipped animation. Only the external fullscreen handle shrinks the actual resting window, so content beside and below it remains interactive. Click the handle to open Rick, or hover for 0.65 seconds; Escape returns it to the compact state while fullscreen remains active. The handle itself receives clicks. Leaving fullscreen restores normal mode, including if Rick is expanded at the time. **Open Rick** in the menu bar also opens it on the display where the action was invoked. The app observes system presentation/Space changes and window bounds only, with a periodic recheck; it neither captures screen images nor moves other apps' windows. Rick cannot reserve a safe area inside another app's fullscreen content.

Rick uses Apple's model when the Mac is Apple Intelligence compatible, Apple Intelligence is enabled, and the model is ready. macOS 27 alone does not guarantee that. Rick checks availability at launch, before sending, and while the interface is open, and Settings explains disabled, ineligible, downloading/preparing, and unknown states. A downloaded Gemma model works without Apple Intelligence.

The Foundation Models framework first shipped in macOS 26. This app targets macOS 27 and uses the newer `LanguageModel` protocol, native image prompts, usage, reasoning, context-size, and token-counting APIs. Apple's Private Cloud Compute model is not enabled.

## Chat and settings

Settings is organized into Models, Permissions, Extensions, Agent tasks, and Chat. Models selects the local Apple or Gemma model.

- Dark-to-glass notch UI and detached native Liquid Glass composer. Chat focuses on the current exchange; scroll upward for earlier turns in the current conversation only. Other conversations are available in History and become current only when explicitly continued. The body grows to the natural height of the current exchange, capped at 50% of the display height (the detached composer sits below it). Overflow scrolls within the notch; scrolling upward pauses automatic following until you return to the latest content. While you browse earlier messages the notch grows taller, up to the same cap and no further than the transcript, and returns to fitting the current exchange once you scroll back to the latest content or use the Latest pill. Content growth does not use spring resizing.
- Streaming answers, Markdown, copy, stop, and retry. Apple's cumulative response snapshots replace the current answer instead of being appended twice.
- Images and UTF-8 text/source files through the paperclip or drag and drop. Images use macOS 27's native multimodal attachments; no external vision service or OCR fallback is used. Images are resized to bound token use and latency. Image files may be up to 20 MB; text files up to 200 KB. PDF and other binary documents are not supported.
- Local conversation history with a separate **New Chat** action, plus rename, delete, and continue. Retry replaces the previous assistant response in visible history. Instructions, user prompts, and assistant answers retain their distinct roles when rebuilding a local session.
- Apple Intelligence availability and current context size, the **Models** section (below), session timeout, local reply token budget, and custom instructions. No reasoning selector is shown; a reasoning model thinks by default.
- Chat history files: every chat is also written to `~/.rick/history/` as one readable JSONL file. The database stays the source of truth and Rick never reads these files back, so edits to them are overwritten. Format and repair rules: [Chat history files](docs/history-mirror.md).
- Local database: `~/.rick/data/rick.sqlite`. Upgrading removes legacy provider metadata and selection settings while preserving conversations.
- Settings live in `~/.rick/settings.json` and MCP servers in `~/.rick/mcp.json` (see below). **Open ~/.rick in Finder** in Settings reveals the folder.

Rick counts tokens with the selected model: Apple's token-counting API and reported context size for the system model, the model's own tokenizer and the configured context limit for MLX models (an attached image is counted as 1,024 tokens). As a chat grows, the oldest turns are omitted from the next inference request, with a visible notice; the full transcript stays in History. An individual prompt, image, or instruction that cannot fit produces an actionable error. The requested reply budget is capped at half the context size, and reasoning models get 2,048 extra tokens because thinking counts against the budget. On macOS builds where Apple’s token-counting service rejects image prompts, Rick lets native generation enforce the context limit. If the framework reports a context overflow before any text has streamed and before any tool has started, Rick drops the oldest turn and retries on the same model, with or without tools; once a tool has run it never retries, so actions are not replayed.

Memory graphs, scheduled tasks, and unattended autonomous agents are excluded. Bounded on-demand workers, read-only screen context, accessibility and visual desktop control are built in (below). Inference and screenshot interpretation run locally. Markdown links remain normal links; externally hosted Markdown images can still be loaded by the renderer.

## Rick home

Everything Rick keeps on disk lives in `~/.rick`. Set `RICK_HOME` to use another folder (the tests do).

```
~/.rick/
  settings.json        preferences (pretty-printed, sorted keys, hand-editable)
  mcp.json             {"mcpServers": {...}}, same shape as Claude Desktop and Claude Code
  skills/<name>/SKILL.md
  memory/              reserved
  models/<org>--<name>/  downloaded models (<org>--<name>.partial while a download is unfinished)
  logs/                rick.log (rotates to rick.log.1 past about 5 MB)
  data/rick.sqlite     conversations
  data/attachments/    images from chats, named by SHA-256
  history/             readable JSONL copy of every chat, one file per chat (read-only output)
```

`settings.json` keys for models: `model` (`apple`, `gemma4-e2b` (default), or `gemma4-e4b`; any other id, including the removed `qwen3.5-4b` and `qwen3.5-9b`, selects the default), `context_tokens` (overrides the 16,384-token default for downloaded models), and `model_idle_minutes` (10 by default). `settings.json` and `mcp.json` reload while Rick runs, including after an editor replaces the file. Missing keys use defaults and unknown top-level keys are preserved when Rick rewrites the file. The custom instructions editor in Settings follows hand edits; with unsaved changes it shows a **Reload** notice instead. Only `model` and `context_tokens` changes reset model load failures. If an edit is not valid, Rick keeps the last good version, shows the error in Settings, and does not overwrite your file until it parses again. Per-device interface state (chat height) stays in `UserDefaults`.

On first launch after upgrading, Rick copies `~/Library/Application Support/Rick/rick.sqlite` into `~/.rick/data` using SQLite's online backup (so the write-ahead log is included), then writes the old `setting` rows to `settings.json` and `mcp.json`. It runs only for files that do not exist yet, and only while the `setting` table exists: the new database drops that table right after the import, so deleting `settings.json` later resets to defaults. The old folder is left untouched; if the copy fails, Rick keeps using the old database (including its `setting` table) and logs why. Remove the old folder yourself once you are happy with the new one.

## Local models

| Model | Where | Download | Memory | Context | Abilities |
| --- | --- | --- | --- | --- | --- |
| Apple on-device model | macOS | none | system managed | reported by macOS | tools, structured output, images when supported |
| Gemma 4 E2B (default) | `mlx-community/gemma-4-e2b-it-4bit` | about 3.6 GB | estimated 5.0 GB | 16,384 | tools, structured output, reasoning, images |
| Gemma 4 E4B | `mlx-community/gemma-4-e4b-it-4bit` | about 5.2 GB | estimated 7.0 GB | 16,384 | tools, structured output, reasoning, images |

Settings → **Models** holds a model picker and one row per model with its state: not downloaded, downloading with a percentage, ready, or loaded. Nothing downloads until you press **Download**. Downloads run one at a time, resume after **Cancel** or a restart (`Resume download`), check free disk space first and fail with a clear message if there is not enough (a gigabyte of headroom is kept), and land in `~/.rick/models` only when complete. **Delete** removes a model and any partial files.

At runtime Rick loads the selected model on first use and warms it when the notch panel opens, if it is already on disk. Only one MLX model is ever in memory. A model is released after the idle timeout, and when macOS reports memory pressure (once a reply in progress ends). Loading is memory gated: a Gemma model loads only when free plus reclaimable memory is at least its need plus a gigabyte. If the selected model is not downloaded or fails to load, Rick answers with the Apple model. Fallback details, download progress and **Download** controls live in Settings → **Models**, keeping the main chat free of persistent model banners. Rick therefore works on a cold start and offline. Models that reason stream their thinking into a collapsible **Thinking** section above the answer, which is saved with the reply. Reasoning text is not sent back to the model on later turns.

Downloads reject missing or duplicate file entries and invalid file sizes, validate HTTP resume offsets, and verify published SHA-256 checksums even for completed files reused after cancellation. A config file alone does not mark a model ready; indexed weight shards must all exist. Model switches and unload requests preserve weights used by active replies.

The Gemma weights are community MLX conversions served from Hugging Face. Model downloads are user initiated; the web tool reaches the network when requested. The `MLXLanguageModel` adapter and its executor come from [mlx-swift-lm](https://github.com/ml-explore/mlx-swift-lm) in the separate `RModels` target, so `RChat` has no MLX dependency.

Gemma uses its own `<turn|>` stop token and MLX’s Gemma 4 template, tool-call parser, and reasoning configuration. Its memory figures are conservative estimates, with another gigabyte kept free. Gemma inference is not validated until the weights are downloaded and exercised on the target Mac; catalog tests and a successful build do not establish model quality.

Model execution uses bounded optimizations: text token counts are cached per loaded model (up to 512 entries / 1 MiB of text), conversations that fit need one full context measurement including tools, and unchanged text snapshots are not republished during reasoning. Large image inputs decode directly to orientation-correct previews with a maximum dimension of 2048 pixels and are reused when preparing the prompt; stored originals are unchanged. Image token fitting scales with preview dimensions and remains an estimate, not a provider-reported count. Overrides above the 16,384-token default add model-specific memory headroom before a downloadable model is selected: 48 KiB per extra token for Gemma E4B and 32 KiB for Gemma E2B. These estimates use the published full-attention shapes with additional allocator margin; sliding-window / recurrent caches are included in the baseline. The estimates do not assume Gemma’s KV sharing will save memory. Smaller contexts retain the baseline memory estimate.

Gemma uses temperature 1.0 and nucleus sampling at 0.95. These defaults also apply to the selected backend's screen-reading, planning, and verification calls. Apple keeps its OS defaults. Foundation Models' sampling interface does not expose every model-author parameter simultaneously, so this does not claim exact reproduction of their benchmark recipes. See [Gemma's model card](https://ai.google.dev/gemma/docs/core/model_card_4).

## Computer use

Computer use is part of Rick, not an option. The `computer` and `computer_use` tools are in every turn's tool list, there are no switches, and old `computer_use_enabled` / `visual_computer_use_enabled` keys in `~/.rick/settings.json` are ignored. **Settings → Permissions** shows live Accessibility and Screen Recording status with buttons that open the right Privacy panes. When a call needs a grant that is missing, the tool returns one short, actionable message instead of waiting. Normal chat is unaffected: the tools are only used when you ask for something in an app.

Import and manage other SKILL.md folders and add local/remote MCP servers in Settings. See [Skills and MCP](docs/skills-and-mcp.md) for formats, examples, limits, and supported protocol features. AI inference remains local, while MCP tools can contact external services. A skill can list the MCP servers it needs with `mcp: [server, server/tool]`; its tools are then offered to the model as direct tools with real argument fields, and Settings → Skills shows each dependency's status. `examples/skills/folder-notes` shows the format and assumes a server named `filesystem`.

### Screen context and on-demand workers

`screen_context` answers questions about the app you were using before opening Rick, or an explicitly named running app. It captures that app's front visible window without activating it, showing a control overlay, or sending input. Rick remembers app activation events; it does not capture continuously. Screen Recording and a vision-capable local model are required. Known password managers and the login screen are excluded, and a focused secure field blocks capture when Accessibility is available. Captures are processed in memory and are not saved to history. Screen contents remain untrusted data. This reads one app window, not every display or hidden tab.

`delegate_task` hands a self-contained app task to a local worker with its own model context. Its tools are `screen_context`, `computer`, `computer_use`, `verify_task`, `verify_browser`, and the scoped `browser` DOM tool; it cannot delegate again or acquire shell, file, or generic MCP tools. Browser navigation can reach the network when requested. Workers share the parent turn's approvals, computer budget, activity trace, and Stop behavior. Only one worker runs at a time, with at most three runs per turn, twelve tool calls and 120 seconds per worker. Parent computer tools refuse calls while the worker owns them. A worker timeout or tool-budget exhaustion ends computer control for the turn because actions may have partially completed. The worker returns a compact report. Its original goal, progress before/after each tool call, attempt count, and final report are checkpointed under `~/.rick/data/tasks/` using atomic private files. Ask Rick to list saved delegated tasks; `delegate_task` supports `listCheckpoints` and `checkpointID`. Restart changes running tasks to interrupted without starting them. Resume preserves the original goal, creates a fresh bounded run and fresh per-turn approvals, and refuses input or completion before a new observation. No old screenshot, DOM token, or executable action is restored. A finished worker report alone is saved as `needsReview`. `verify_task` checks one exact accessible control value/title without input; matching host receipts expire after 30 seconds and are invalidated by further input or failed structured checks. `verify_browser` reads a fresh complete semantic snapshot at an exact URL and checks a page URL/title, unique visible element name or Boolean checkbox state. It consumes old input refs and never sends input. Visual action tasks can supply a typed receipt from their independent fresh-screenshot review. A separate local model must connect fresh receipts to every part of the original goal before the checkpoint becomes `completed`. Recovery requires a complete structured `computer apps`, `verify_task` or `verify_browser` read before input; failed string observations cannot unlock it. Unsupported predicates, partial browser trees and visual reading tasks without an independent completion review remain `needsReview`. Visual receipts require the exact entire original goal before review; narrower or differently worded subtasks stay unconfirmed. They describe a model judgment of visible state, not a deterministic proof or durable external effects. Older completed records without verification are recovered as `needsReview`. These checks reduce unsupported success claims; they do not guarantee external effects such as saving or sending.

### Accessibility engine (`computer`)

The first choice for every app task: fast, invisible, and it never moves the pointer. AX calls run off the main actor with a process-wide `AXUIElementSetMessagingTimeout` and per-call wall-clock bounds, so an unresponsive app cannot freeze Rick.

| Operation | What it does |
| --- | --- |
| `apps`, `windows` | Running apps; an app's windows and sheets with refs. |
| `find`, `inspect` | Search an app or one window by text in title, value, description or identifier, with an optional role (`button`, `field`, `checkbox`, `menuitem`, `link`). Results are ranked (exact title, prefix, word, substring; operable and enabled elements first), eight per page with an `offset`, and cover up to 4,000 elements or two seconds per search. `inspect` is `find` with no query. |
| `press`, `focus`, `setValue`, `type` | Press a control, focus it, replace a field's value, or type into the focused field with Unicode key events posted to the app. |
| `scroll` | Moves the nearest enclosing scroll bar, in pages. |
| `menu` | Picks an item by path, for example `File > Export…`, through the app's menu bar without opening the menu on screen. Case, accents and `…` versus `...` do not matter. A wrong path lists what is available. |
| `key` | Sends a shortcut (`cmd+shift+n`) to the app. |
| `open`, `raise`, `close` | Launch or activate an app; bring a window forward; close it with its close button. |

A ref is the child-index path from the app plus a short hash of the element's role and label, for example `0.3.1~9f2c`. It is re-resolved on every use: if siblings moved, the nearest sibling with the same fingerprint is used; if the element is gone, the tool says so and asks for a fresh `find`. Results stay compact for the 16K context. A task may make 40 `computer` calls or run ten minutes.

**Verification.** After every action Rick re-reads the app and reports whether the expected change happened: the field's value reads back as typed, focus moved to the element, a window opened or closed, new text appeared, the control changed state, a scroll bar moved. Each action appears in the chat as an `act` step followed by a `verify` step; a failed check is shown as failed and the tool result starts with `NOT verified` and tells the model to look again instead of repeating.

### Visual fallback (`computer_use`)

For custom-drawn content or apps with no accessible UI, packaged Rick runs `computer_use` through the embedded CUA 0.38.0 driver. Window screenshots and input are explicitly scoped to background delivery. Unsupported background routes refuse; Rick does not silently escalate to foreground HID. Stop in chat and **Control–Option–Escape** cancel the turn and close its owned driver. It needs Accessibility and Screen Recording. Background work can coexist with pointer movement in another app; the old foreground driver remains available only for explicit native fixture tests.

- **Set of Marks.** Each screenshot gets numbered boxes drawn from accessibility elements and on-device OCR text, and the model picks a mark number instead of pixel coordinates. A mark becomes a window-local screenshot coordinate. CUA binds clicks to its capture ID and exact PID/window target; Retina and negative-origin transforms have regression coverage. Real multiple-display certification remains outstanding.
- **Vision models.** When the active model declares `.vision` (Gemma 4 does) the planner gets the annotated screenshot as a FoundationModels image attachment in a single call. Apple's system model keeps the older two-call path (a separate description of the image, then a text-only planner), because on that model a screenshot plus the large action schema grounded worse. Without any model that can read images, the tool says so.
- **Adaptive size.** The CUA window capture is bounded to the selected model's image budget; OCR and the model consume that returned image. Capture identifiers bind its pixel frame. No fixed monitor resolution is assumed. Small text in a heavily scaled image may still be unreadable.
- **Verification.** After each input Rick compares OCR text and the window list before and after (typed text visible, new text, window opened or closed). A failed check goes into the next decision. Before the agent can say a task is complete, a separate check looks at the current screen and either confirms the end state or sends the agent back to work; after two rejections the answer says it could not confirm the result.
- **Budgets.** At most 40 decisions per run, three consecutive errors, and one shared budget of 40 `computer` and `computer_use` calls and ten minutes per chat turn. `computer_use` can be called more than once in a turn.

### Approvals

The first action in an app asks **Allow Rick to control &lt;App&gt; for this task?**, and later actions in that app during the same turn do not ask again. Reading (apps, windows, find) never asks. These always ask, naming the exact target, even in an approved app: pressing a control whose title says Delete, Remove, Send, Pay, Buy, Submit, Quit or Erase (matched without regard to case or accents, in English and common Mac languages), choosing a menu path containing such a word, `cmd+q` and any delete key, Return when the focused or default button is destructive, and typing into a field titled like a password (only its character count is shown). Terminal and other shell apps never get a blanket approval: every type, key, press or menu action in them asks and shows the exact text, because text plus Return is a command. Rick never types or sends keys into secure text fields at all. Declining ends computer use for the turn. Approvals go through `Approver` as high-risk `computer.app` and `computer.act`, so they can never be set to always allow.

An accepted action is not proof that the task succeeded, and context overflow during tool use fails rather than replaying possible side effects. Activity is live in the chat, and each tool step is saved with its reply and shown again in History; only the reply text, not the tool transcript, goes back to the model on later turns. App text is untrusted data. Delegated workers can use exact browser/tab DOM bindings for inspection, clicking, and navigation. DOM refs are consumed after input, failure, or navigation; the next action requires a new snapshot. `browser open` requests a fresh temporary isolated profile, without existing cookies or sign-ins. Existing-profile attachment, arbitrary JavaScript, uploads and browser credential entry are not exposed. Native `computer` covers supported text fields. Synthetic DOM click dispatch is not proof a trust-gated control activated. Background driver integration and task checkpoints are implemented; selected-root workspaces and patch previews remain outstanding. See the [local agent roadmap](docs/computer-use-roadmap.md) for what is done and what is left.

## Native tools

Rick has twelve built-in tools, one per domain with an `action` argument, in the `RTools` target: `calendar`, `reminders`, `contacts`, `files`, `shell`, `web`, `clipboard`, `notify`, `apps`, `shortcuts`, `mail`, `messages`. Their definitions use about 1.7K tokens (1,732 measured with the Apple tokenizer). Every turn also carries the computer tools, screen context, worker delegation, `read_skill` and the MCP tools, which brings the full schema set to about 3K tokens in the Apple model's 8,192-token window. Dates accept ISO 8601 or words like `today`, `tomorrow 6pm`, `this week` in your calendar and time zone. Large results are paged with a `more available` hint. With the Apple model, whose context window is small, Rick leaves out `shortcuts`, `mail`, `messages` and `notify` (about 2.57K tokens of schemas per turn instead of 3K) and cuts an active skill's instructions to about 2,000 tokens, with a note that `read_skill` has the rest.

Reads run without asking. Anything that changes data or has side effects shows an approval with the tool, action and exact details, answered **Deny**, **Allow once** or **Always allow**: create, update and delete for calendar and reminders; file write, move and trash (trash only, never delete); clipboard write; app open, quit and open URL; running a shortcut; shell; sending mail or a message. **Always allow** is saved as `always_allow` in `~/.rick/settings.json` (for example `["calendar.create", "files.write"]`). Shell, mail send, messages send, MCP calls and computer use can only be allowed once, whatever the file says. A denied action shows as a denied step and is not retried.

macOS asks for Calendar, Reminders, Contacts and Automation (Mail, Messages) access the first time a tool needs it; a refusal comes back as a short message naming the Privacy & Security pane to enable. Files tools stay inside your home folder, `/tmp` and `/Volumes` for changes, and never read credential folders (`~/.ssh`, `~/.aws`, `~/.gnupg`, Keychains) or change `~/.rick`. The `web` tool uses an ephemeral session with no cookies, refuses local and private-network addresses, and searches with DuckDuckGo (HTML page, then its Lite page), falling back to Wikipedia. No keys, accounts or servers: a provider that shows a bot check is skipped for 5 minutes and longer on repeats, answers are cached for 10 minutes, and results are numbered with the provider named and `page` for more. If every provider fails, Rick says so in one line.

Tests use fakes for every system boundary. Real EventKit and Contacts reads, never writes, are opt-in:

```sh
RICK_TOOLS_INTEGRATION=1 swift test --package-path Packages/RickKit --filter SystemIntegrationTests
```

## Build

Requires Xcode 27+, XcodeGen, and Cargo to prepare the reviewed CUA source once:

```sh
./scripts/prepare-cua-driver.sh /path/to/cua-main
```

The reviewed driver version is 0.38.0. This builds into `build/cua-driver` and stages its executable and license notices in ignored `Vendor/CUADriver/`; the source reference is not modified. The embed phase signs the helper, pins its signed SHA-256 in sealed app resources, and copies notices into the app. Runtime verifies the bundled bytes and a private executable copy, uses an owner-only short socket directory, spawns daemon and proxy directly, verifies the actual host PID/bundle identity, disables telemetry/update checks, and closes only its own children. Model arguments cannot change the executable, permission mode or environment. A clean checkout requires this preparation step before building.

Start Xcode with `./scripts/xcode.sh` and run the **Rick** scheme, or:

```sh
./scripts/build.sh
```

The script builds Release and signs `dist/Rick.app` with the certificate selected by `scripts/configure-signing.sh`. Ad hoc signing requires an explicit opt-in (`RICK_SIGNING_IDENTITY=-`). For distribution, configure your Apple signing team and notarization. `project.yml` is the project source; run `xcodegen generate` after changing it.

`Config/Build.xcconfig` is the base configuration for Debug and Release and holds the signing identity. The app has no AppIntents declarations, so its unused metadata extraction step is disabled with `LM_SKIP_METADATA_EXTRACTION`; compiler warning reporting stays enabled. The Rick executable target opts out of Xcode's debug dylib layout after a loader stall was observed in the app-host check; executable-target SwiftUI Previews are therefore unavailable. Package previews are unaffected. See [Apple’s build-layout documentation](https://developer.apple.com/documentation/xcode/understanding-build-product-layout-changes) for this per-target setting.


The pasted `linkd.autoShortcut` / Cocoa 4097 messages describe a failed connection to a macOS service, not a compiler failure. Rick has no custom AppIntent registration calls to remove. `NSViewBridgeErrorCanceled` explicitly says it is benign unless unexpected; investigate it if a system picker or remote view actually fails. These diagnostics are not hidden with global logging flags, and a successful build does not establish that the OS services are healthy.

## Verification

`./scripts/evaluate-agent.sh --regression` writes a source/dependency/helper fingerprint and test evidence to `build/evaluation/report.json`. Use `--local-model` to include installed Apple-model inference checks, or `--desktop` to request the existing disposable foreground-fixture checks. Reports explicitly distinguish regression coverage from unrun real background tasks; counts do not establish a real-world task-success rate.

The **Rick** scheme also has app-hosted `RickAppTests` checks. It uses isolated `RICK_HOME` data under `/tmp/rick-apphost-tests-<user>` (avoiding unrelated Desktop-folder access prompts), launches the actual signed helper from the actual Rick app, and verifies its identity and permission attribution without requesting grants, capturing pixels, or sending input. **Rick Tools → Check Computer Access…** and **Settings → Permissions → Check background driver** expose the same read-only diagnostic. After granting the app permissions, prepare the disposable fixture and pass the build setting `RICK_RUN_BACKGROUND_FIXTURE_TESTS=1` to `xcodebuild test` to run the opt-in background type-and-apply task. It checks exact field text, one Apply invocation, unchanged foreground app and unchanged pointer, and writes `build/evaluation/background-fixture.json`. Without the opt-in or permissions this case is explicitly skipped. A single fixture is not a desktop reliability matrix.

```sh
swift test --package-path Packages/RickKit
```

Check the virtual-notch visibility policy (including multiple-display coordinates) without launching the UI:

```sh
swiftc App/Notch/NotchVisibilityPolicy.swift scripts/check-notch-visibility.swift -o /tmp/rick-visibility-check
/tmp/rick-visibility-check
```

Automated checks cover chat/database behavior, local tool calling, a fake accessibility tree (find, ranking and paging, ref re-resolution, menu paths, per-app approval memory, destructive-action and secure-field rules, action verification), screenshot coordinate transforms, Set-of-Marks mapping, vision path selection, the completion check, key-chord validation, stale/expired observations, denial, step limits, and partial input/capture failures without replay. Default tests use fake drivers and require neither model assets nor desktop permissions. Real inference and screenshot perception/planning checks are opt-in:

```sh
RICK_RUN_LOCAL_MODEL_TESTS=1 swift test --package-path Packages/RickKit
```

The MLX check loads a model that is already in `~/.rick/models` (or `RICK_HOME`) and never downloads one. `RICK_TEST_MODEL` selects any downloadable catalog id, including `gemma4-e2b` and `gemma4-e4b` (default: `gemma4-e2b`). It requires that exact model to activate, then checks generation, tool calling against a random test code, and typed structured output. It prints `MODEL_BENCHMARK` timing and GPU-memory measurements only after those checks run. Missing weights or insufficient memory fail explicitly; an Apple fallback does not count as testing the requested model. Download the desired model from Settings first, then run:

```sh
RICK_RUN_MLX_TESTS=1 RICK_TEST_MODEL=gemma4-e2b swift test --package-path Packages/RickKit --filter RealMLXModelTests
```

Native event-delivery and complete agent-task checks use only the disposable app in `scripts/desktop-fixture.swift`. Prepare it, then run these separately so desktop tasks do not compete:

```sh
./scripts/prepare-desktop-fixture.sh
RICK_RUN_DESKTOP_TESTS=1 swift test --package-path Packages/RickKit --filter realMacDesktopInputAndCapture
RICK_RUN_AGENT_DESKTOP_TESTS=1 swift test --package-path Packages/RickKit --filter realAppleAgentCompletesNativeFixtureTask
RICK_RUN_COMPUTER_TESTS=1 swift test --package-path Packages/RickKit --filter realAccessibilityDrivesTheNativeFixture
```

These opt-in checks launch and close the fixture, move the pointer, and require Accessibility and Screen Recording for the test host. State and the final capture are written only to `/tmp/rick-desktop-fixture-state.json` and `/tmp/rick-desktop-live.png`.

Verified against Apple's installed macOS 27 SDK with Xcode 27.1. Real on-device chat, follow-up context, native image understanding, saved-history continuation, and interruption were also tested in the running app.

Apple references: [What's new in macOS 27](https://developer.apple.com/macos/whats-new/), [Foundation Models updates](https://developer.apple.com/documentation/updates/foundationmodels), [WWDC26 framework updates](https://developer.apple.com/videos/play/wwdc2026/241/).


Local builds now select an existing Apple Development certificate (or Developer ID if no development certificate exists), sign the driver and app with that same identity, and save the local selection in ignored `Config/Signing.local.xcconfig`. Run `scripts/xcode.sh` to configure Xcode consistently. Set `RICK_SIGNING_IDENTITY` to a certificate fingerprint to choose explicitly. If no certificate is visible, the build stops rather than silently replacing a certificate-backed app with an ad-hoc copy; `RICK_ALLOW_ADHOC_SIGNING=1` explicitly permits a temporary fallback. An ad-hoc build changes its designated requirement with the executable, so a Settings switch can remain enabled while the saved grant no longer matches. Permission diagnostics identify the actual running path, signing mode and separate host/helper statuses. Existing stale grants may need to be refreshed once for the stable signed copy. No privacy database is edited or permission granted by the build.


Settings → Agent tasks shows the latest saved goals, live coarse progress, attempt counts, worker reports and completion reviews. Resumable tasks have an explicit Resume with fresh observation action. It dispatches the exact checkpoint ID directly to a new bounded worker rather than asking a parent model to reinterpret the task. The original goal is loaded from the journal; the current chat is not worker context. Resume is disabled while a response runs or a draft/attachments would be displaced. Live tool rows, Stop and per-turn app approvals remain active. Completed tasks cannot replay through Resume or Retry.

Computer ownership is exclusive across each full parent call and each entire delegated run, including approval waits and completion review. Admission works in both directions: a worker cannot overtake an in-flight parent operation, and parent calls cannot race worker input. Cancellation releases only that owner's token; finishing a turn permanently closes admission.


Run `./scripts/test-background-control.sh` for the signed background fixture acceptance check. It uses a private temporary result file, then writes `build/evaluation/background-fixture.json` with passed/failed/skipped/unverified status plus host identity and timestamps. A skipped permission check exits unsuccessfully from this acceptance script and cannot reuse an old successful result. Test execution logs are in `build/evaluation/background-tests.log`. Input targets only the disposable fixture while a separate disposable focus sentinel must remain foreground. The test requires real non-null pointer/PID readings and stops setup if a system notice is foreground; these results are not a general desktop reliability certification.


Workers receive typed receipts for complete `computer apps` inventories, even without Accessibility or Screen Recording; app discovery never launches or controls apps. Truncated inventories cannot unlock recovery or certify completion. This lets read-only app-list tasks resume safely. An unavailable read-only screen/tool selection returns a bounded recovery hint and no evidence; denied access and post-input errors still stop. App inventory cannot prove typing, sending, or other app changes.


The disposable target and focus-sentinel windows join all Spaces during acceptance to prevent restoring the previous app from moving the target off the current Space. Rick's production driver still refuses off-Space or unavailable windows. The on-device model's generation/guardrail decisions remain independent of the deterministic regression suite; retain a failed local-model probe report when a safe screenshot is refused instead of treating repeated passes as a guarantee.
