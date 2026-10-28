# Rick

Rick is a native macOS 27+ notch chat app. All inference runs on this Mac through the Foundation Models framework: Apple's on-device `SystemLanguageModel`, or an open model (Qwen3.5) that runs on MLX behind the same `LanguageModel` interface. It has no cloud model adapter, API key field, provider account, or fallback to a hosted model.

## Requirements and launch

Open `dist/Rick.app`. Hover over or click the notch, or choose **Open Rick** from the **Rick** menu. Displays without a physical notch get a compact notch at the top center.

On **external displays in native fullscreen**, the resting notch reduces to a neutral **48 × 6-point glass handle**. Compact mode requires both macOS's system fullscreen presentation flag and full-height window coverage of that display (including split fullscreen layouts); an ordinary overlapping or maximized desktop window is not enough. Built-in displays, including models without a physical notch, retain the normal notch. Normal open/close transitions keep the original fixed hosting window for unclipped animation. Only the external fullscreen handle shrinks the actual resting window, so content beside and below it remains interactive. Click the handle to open Rick, or hover for 0.65 seconds; Escape returns it to the compact state while fullscreen remains active. The handle itself receives clicks. Leaving fullscreen restores normal mode, including if Rick is expanded at the time. **Open Rick** in the menu bar also opens it on the display where the action was invoked. The app observes system presentation/Space changes and window bounds only, with a periodic recheck; it neither captures screen images nor moves other apps' windows. Rick cannot reserve a safe area inside another app's fullscreen content.

Rick uses Apple's model when the Mac is Apple Intelligence compatible, Apple Intelligence is enabled, and the model is ready. macOS 27 alone does not guarantee that. Rick checks availability at launch, before sending, and while the interface is open, and Settings explains disabled, ineligible, downloading/preparing, and unknown states. A downloaded Qwen model works without Apple Intelligence.

The Foundation Models framework first shipped in macOS 26. This app targets macOS 27 and uses the newer `LanguageModel` protocol, native image prompts, usage, reasoning, context-size, and token-counting APIs. Apple's Private Cloud Compute model is not enabled.

## Chat and settings

- Dark-to-glass notch UI and detached native Liquid Glass composer. Chat focuses on the current exchange; scroll upward for earlier turns. The body grows to the natural height of the current exchange, capped at 50% of the display height (the detached composer sits below it). Overflow scrolls within the notch; scrolling upward pauses automatic following until you return to the latest content. Content growth does not use spring resizing.
- Streaming answers, Markdown, copy, stop, and retry. Apple's cumulative response snapshots replace the current answer instead of being appended twice.
- Images and UTF-8 text/source files through the paperclip or drag and drop. Images use macOS 27's native multimodal attachments; no external vision service or OCR fallback is used. Images are resized to bound token use and latency. Image files may be up to 20 MB; text files up to 200 KB. PDF and other binary documents are not supported.
- Local conversation history with a separate **New Chat** action, plus rename, delete, and continue. Retry replaces the previous assistant response in visible history. Instructions, user prompts, and assistant answers retain their distinct roles when rebuilding a local session.
- Apple Intelligence availability and current context size, the **Models** section (below), session timeout, local reply token budget, and custom instructions. No reasoning selector is shown; a reasoning model thinks by default.
- Local database: `~/.rick/data/rick.sqlite`. Upgrading removes legacy provider metadata and selection settings while preserving conversations. Rick no longer accesses Keychain.
- Settings live in `~/.rick/settings.json` and MCP servers in `~/.rick/mcp.json` (see below). **Open ~/.rick in Finder** in Settings reveals the folder.

Rick counts tokens with the selected model: Apple's token-counting API and reported context size for the system model, the model's own tokenizer and the configured context limit for MLX models (an attached image is counted as 1,024 tokens). As a chat grows, the oldest turns are omitted from the next inference request, with a visible notice; the full transcript stays in History. An individual prompt, image, or instruction that cannot fit produces an actionable error. The requested reply budget is capped at half the context size, and reasoning models get 2,048 extra tokens because thinking counts against the budget. On macOS builds where Apple’s token-counting service rejects image prompts, Rick lets native generation enforce the context limit. If the framework reports a context overflow before any text has streamed and before any tool has started, Rick drops the oldest turn and retries on the same model, with or without tools; once a tool has run it never retries, so actions are not replayed.

Voice, memory graphs, scheduled tasks, and background agents are excluded. Experimental accessibility and visual desktop control are available as opt-ins (below). Inference and screenshot interpretation run locally. Markdown links remain normal links; externally hosted Markdown images can still be loaded by the renderer.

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
```

`settings.json` keys for models: `model` (`apple` or `qwen3.5-4b`), `deep_mode` (true uses Qwen3.5 9B when memory allows), `context_tokens` (overrides the 16,384-token default for downloaded models), and `model_idle_minutes` (10 by default). `settings.json` and `mcp.json` reload while Rick runs, including after an editor replaces the file. Missing keys use defaults and unknown keys are ignored. If an edit is not valid, Rick keeps the last good version, shows the error in Settings, and does not overwrite your file until it parses again. Per-device interface state (selected tab, chat height) stays in `UserDefaults`.

On first launch after upgrading, Rick copies `~/Library/Application Support/Rick/rick.sqlite` into `~/.rick/data` using SQLite's online backup (so the write-ahead log is included), then writes the old `setting` rows to `settings.json` and `mcp.json`. It runs only for files that do not exist yet, and only while the `setting` table exists: the new database drops that table right after the import, so deleting `settings.json` later resets to defaults. The old folder is left untouched; if the copy fails, Rick keeps using the old database (including its `setting` table) and logs why. Remove the old folder yourself once you are happy with the new one.

## Local models

| Model | Where | Download | Memory | Context | Abilities |
| --- | --- | --- | --- | --- | --- |
| Apple on-device model | macOS | none | system managed | reported by macOS | tools, structured output, images when supported |
| Qwen3.5 4B (default) | `mlx-community/Qwen3.5-4B-4bit` | about 3.1 GB | about 4.5 GB | 16,384 | tools, structured output, reasoning, images |
| Qwen3.5 9B (Deep) | `mlx-community/Qwen3.5-9B-4bit` | about 6.0 GB | about 7.5 GB | 16,384 | tools, structured output, reasoning, images |

Settings → **Models** holds a model picker, the **Deep mode** switch, and one row per model with its state: not downloaded, downloading with a percentage, ready, or loaded. Nothing downloads until you press **Download**. Downloads run one at a time, resume after **Cancel** or a restart (`Resume download`), check free disk space first and fail with a clear message if there is not enough (a gigabyte of headroom is kept), and land in `~/.rick/models` only when complete. **Delete** removes a model and any partial files.

At runtime Rick loads the selected model on first use and warms it when the notch panel opens, if it is already on disk. Only one MLX model is ever in memory. A model is released after the idle timeout, and when macOS reports memory pressure (once a reply in progress ends). Deep mode is memory gated: Qwen3.5 9B loads only when free plus reclaimable memory is at least its need plus a gigabyte, otherwise Rick uses Qwen3.5 4B and says so. If the selected model is not downloaded or fails to load, Rick answers with the Apple model and shows a short notice above the composer, with a **Download** button when the cause is a missing download. Rick therefore works on a cold start and offline. Models that reason stream their thinking into a collapsible **Thinking** section above the answer, which is saved with the reply. Reasoning text is not sent back to the model on later turns.

The Qwen weights are community MLX conversions served from Hugging Face; the only network access Rick makes on its own is the download you start (the `web` tool reaches the network only when you ask for it). The `MLXLanguageModel` adapter and its executor come from [mlx-swift-lm](https://github.com/ml-explore/mlx-swift-lm) (pinned to 3.32.x) in the separate `RModels` target, so `RChat` has no MLX dependency.

## Computer use (experimental)

Rick remains a general chat assistant. Enable **Settings → Skills → computer-use**, then expand **Computer-use skill permissions** to configure it. Invoke it with **$computer-use**, or request a task in apps. Normal messages keep the regular chat model; enabling this skill alone never starts a desktop session. Manually grant Rick Accessibility when using app control. The setting defaults to off and persists locally.

Import and manage other SKILL.md folders and add local/remote MCP servers in Settings. See [Skills and MCP](docs/skills-and-mcp.md) for formats, examples, limits, and supported protocol features. Skills provide instructions and text references; MCP supplies external tools. AI inference remains local, while MCP tools can contact external services.

With visual mode off, Rick exposes a native Foundation Models `computer` tool with four operations: list running apps, inspect a selected app's accessibility tree, press an observed control, and replace the value of an observed non-secure text field. Try a specific request such as “Inspect TextEdit and tell me what controls are available.” Apps must already be running in this mode.

Every change presents a separate **Deny / Allow once** panel showing the app, control, and replacement text when applicable. Deny ends computer use for that turn. Stop cancels a pending approval. Controls must come from the latest observation; IDs expire after 30 seconds and every attempted change invalidates all IDs. Observations are bounded to 32 nodes, depth 8, and an approximately two-second traversal deadline; tool execution is capped at 12 calls per turn. Secure text fields are skipped. Accessible UI text can still include private information elsewhere in an app.

An accepted accessibility action is not proof that the task succeeded. Rick is instructed to inspect the resulting state before reporting success. This verification is model-directed; it is not yet enforced by a task-state machine. Context overflow during tool use fails rather than automatically replaying possible side effects. Retrying a turn manually can propose the same changes again, with new approvals. Activity is shown live in the chat; the full tool transcript is not yet persisted or restored across turns.

### Visual desktop tasks and Rick cursor

Enable **Visual desktop tasks with Rick cursor** inside **Computer-use skill permissions**, then use **Request Screen Recording** and grant Rick Screen & System Audio Recording in System Settings. macOS may require restarting Rick. The installed Apple model must support native image input. Both computer-use switches default to off.

Accessibility mode runs on the selected chat model. Visual mode needs Apple's model for screenshots and runs a separate local **observe → perceive → decide → act → capture** loop. It can open installed apps by bundle ID, list/select windows, see app-filtered screenshots, move/click/double-click/right-click, drag, scroll, type Unicode text without using the clipboard, send shortcuts, and wait for UI updates. Screenshots crop to the target app's visible windows for readability; the agent can request a full app-filtered display view for menu-bar navigation. Images are scaled to at most 1600 pixels on the longest edge. The app's menus and windows can contain sensitive information.

Approve each app once per chat turn with **Allow once** on the app request. Rick can then use that app for the requested task until the turn ends. An indigo pointer with white edging, click feedback, and a **Rick** badge shows action locations; a floating **Stop** panel identifies the app. This uses the shared foreground desktop: apps come forward and the system pointer may move too. It does not reproduce Codex's isolated macOS background control. Move your mouse, type, click Stop, use Chat Stop, or press **Control–Option–Escape** to take over after the first visual observation. User takeover ends that driver; automation must not steal focus back.

Each input requires the latest screenshot ID, expires after 30 seconds, and invalidates the observation before dispatch. A fresh screenshot is captured after every successful action, including partial-action recovery boundaries. The driver checks target identity, bounds, foreground window, and click ownership before input. Secure accessibility fields reject keyboard input; this is not a guarantee that every app correctly marks its password controls. Keyboard and mouse releases are sent after injected presses, including cancellation during a drag.

The local visual observer and typed action planner use separate model calls. On-device Vision OCR provides text centers in screenshot pixel coordinates. The harness binds a decision to the actual screenshot it received, so the model does not need to copy capability tokens. Missing screen evidence becomes an observation rather than guessed input. Each decision retains the goal, latest screen, and the last ten action summaries; prior screenshots are discarded. Repeated clicks at the same target, identical text entry, and repeated identical drags are blocked within a turn, including after a potentially partial dispatch; start a new turn to deliberately repeat them. Tasks are bounded to 40 decisions, 60 tool calls, ten minutes checked between decisions, and three consecutive operation failures. These bounds do not interrupt a single stalled OS or inference call automatically. Turn cancellation propagates to generation and the driver. Activity is live; persistent tool history and task resume are not implemented.

Browser interfaces can be operated visually, but browser DOM integration, durable recovery, locked use, and isolated background control are not implemented. Skills and MCP tool connections are available separately. Broad Codex-level reliability is not established. See the [local agent roadmap](docs/computer-use-roadmap.md) for remaining priorities.

## Native tools

Rick has twelve built-in tools, one per domain with an `action` argument, in the `RTools` target: `calendar`, `reminders`, `contacts`, `files`, `shell`, `web`, `clipboard`, `notify`, `apps`, `shortcuts`, `mail`, `messages`. Their definitions use about 1.7K tokens of the 16K context. Dates accept ISO 8601 or words like `today`, `tomorrow 6pm`, `this week` in your calendar and time zone. Large results are paged with a `more available` hint.

Reads run without asking. Anything that changes data or has side effects shows an approval with the tool, action and exact details, answered **Deny**, **Allow once** or **Always allow**: create, update and delete for calendar and reminders; file write, move and trash (trash only, never delete); clipboard write; app open, quit and open URL; running a shortcut; shell; sending mail or a message. **Always allow** is saved as `always_allow` in `~/.rick/settings.json` (for example `["calendar.create", "files.write"]`). Shell, mail send, messages send, MCP calls and computer use can only be allowed once, whatever the file says. A denied action shows as a denied step and is not retried.

macOS asks for Calendar, Reminders, Contacts and Automation (Mail, Messages) access the first time a tool needs it; a refusal comes back as a short message naming the Privacy & Security pane to enable. Files tools stay inside your home folder, `/tmp` and `/Volumes` for changes, and never read credential folders (`~/.ssh`, `~/.aws`, `~/.gnupg`, Keychains) or change `~/.rick`. The `web` tool uses an ephemeral session with no cookies, refuses local and private-network addresses, and searches with DuckDuckGo (HTML page, then its Lite page), falling back to Wikipedia. No keys, accounts or servers: a provider that shows a bot check is skipped for 5 minutes and longer on repeats, answers are cached for 10 minutes, and results are numbered with the provider named and `page` for more. If every provider fails, Rick says so in one line.

Tests use fakes for every system boundary. Real EventKit and Contacts reads, never writes, are opt-in:

```sh
RICK_TOOLS_INTEGRATION=1 swift test --package-path Packages/RickKit --filter SystemIntegrationTests
```

## Build

Requires Xcode 27+ and XcodeGen. Open `Rick.xcodeproj` and run the **Rick** scheme, or:

```sh
./scripts/build.sh
```

The script builds Release and creates an ad hoc signed `dist/Rick.app` for local use. For distribution, configure your Apple signing team and notarization. `project.yml` is the project source; run `xcodegen generate` after changing it.

## Verification

```sh
swift test --package-path Packages/RickKit
```

Check the virtual-notch visibility policy (including multiple-display coordinates) without launching the UI:

```sh
swiftc App/Notch/NotchVisibilityPolicy.swift scripts/check-notch-visibility.swift -o /tmp/rick-visibility-check
/tmp/rick-visibility-check
```

Automated checks cover chat/database behavior, local tool calling, screenshot coordinate transforms, key-chord validation, stale/expired observations, denial, revocation, step limits, and partial input/capture failures without replay. Default tests use fake drivers and require neither model assets nor desktop permissions. Real inference and screenshot perception/planning checks are opt-in:

```sh
RICK_RUN_LOCAL_MODEL_TESTS=1 swift test --package-path Packages/RickKit
```

The MLX check loads a model that is already in `~/.rick/models` (or `RICK_HOME`) and never downloads one. Download Qwen3.5 4B from Settings first, then run:

```sh
RICK_RUN_MLX_TESTS=1 swift test --package-path Packages/RickKit --filter RealMLXModelTests
```

Native event-delivery and complete agent-task checks use only the disposable app in `scripts/desktop-fixture.swift`. Prepare it, then run these separately so desktop tasks do not compete:

```sh
./scripts/prepare-desktop-fixture.sh
RICK_RUN_DESKTOP_TESTS=1 swift test --package-path Packages/RickKit --filter realMacDesktopInputAndCapture
RICK_RUN_AGENT_DESKTOP_TESTS=1 swift test --package-path Packages/RickKit --filter realAppleAgentCompletesNativeFixtureTask
```

These opt-in checks launch and close the fixture, move the pointer, and require Accessibility and Screen Recording for the test host. State and the final capture are written only to `/tmp/rick-desktop-fixture-state.json` and `/tmp/rick-desktop-live.png`.

Verified against Apple's installed macOS 27 SDK with Xcode 27.1. Real on-device chat, follow-up context, native image understanding, saved-history continuation, and interruption were also tested in the running app.

Apple references: [What's new in macOS 27](https://developer.apple.com/macos/whats-new/), [Foundation Models updates](https://developer.apple.com/documentation/updates/foundationmodels), [WWDC26 framework updates](https://developer.apple.com/videos/play/wwdc2026/241/).
