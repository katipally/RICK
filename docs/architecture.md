# Architecture

How the parts fit together and where they live in the repository.

```
 Rick.app (App/)  SwiftUI notch app, voice, onboarding, App Intents
   |
   +-- links RickKit (Packages/RickKit)  engine, tools, models, store, sync, link
   |
   +-- links librick_computer.a (Driver/, Rust)  computer-use driver, in process
   |
   +-- Contents/Helpers/rick        the rick command (CLI/), talks to the running Rick
   +-- rick-keeper (Keeper/)        launchd agent that holds the Mac awake, reopens Rick
   +-- rick-lidhelper (LidHelper/)  admin helper for closed-lid awake
   +-- Extension/                   Manifest V3 browser extension, relays through rick nm-host

 iOS companion (iOS/, iOSShared/)  syncs with the Mac through iCloud and a direct link
```

## Folder map

| Path | What is there |
| --- | --- |
| `App/` | The macOS app: `Notch`, `Chat`, `Views`, `Voice`, `Onboarding`, `Intents`, `Spotlight`, `Core`, string catalogs and entitlements |
| `Packages/RickKit/` | The SwiftPM package with nearly all logic, one target per concern, each with a test target |
| `Driver/` | Cargo workspace for the computer-use driver, derived from Cua Driver. See [Driver/README.md](../Driver/README.md) |
| `CLI/` | The `rick` command's entry point (`main.swift`); the commands live in `RCLI` |
| `Keeper/` | `rick-keeper`, which holds the Mac awake only while a reason with an end time is live |
| `LidHelper/` | `rick-lidhelper`, the admin helper that makes a closed lid stay awake |
| `Extension/` | The browser extension for the own-browser route |
| `iOS/`, `iOSShared/`, `iOSShare/`, `iOSWidgets/`, `iOSNotify/`, `iOSNotifyService/`, `iOSUITests/` | The iPhone app and its share, widget and notification extensions |
| `Shared/Cards/` | Card UI shared by the Mac and iPhone apps |
| `Config/` | xcconfig files, launchd plists, and the CloudKit schema (`CloudKit/schema.ckdb`) |
| `scripts/` | Build, run, sign, release and evaluation scripts. See [Development](development.md#scripts) |
| `evals/` | The task benchmark and latency tools. See [Development](development.md#measuring-rick) |
| `examples/skills/` | Example `SKILL.md` folders |
| `AppTests/` | App-hosted tests (`RickAppTests`) |
| `docs/` | These pages |
| `project.yml` | The XcodeGen project definition. `Rick.xcodeproj` is generated from it |

## RickKit targets

| Target | What it holds |
| --- | --- |
| `RHome` | Rick's home folder: settings and config files, `SettingsSchema`, backups, data wipe, the shell sandbox profile, the daily brief |
| `RCore` | Shared types: messages, replies, approvals, risk, task records, the price table |
| `RChat` | The chat engine, approvals and grants, audit log, context compaction, the cancel window, driver tool names |
| `RModels` | Cloud model providers and routing (Anthropic, Google, OpenAI chat and responses), model lists and image handling |
| `RTools`, `RToolsCore` | The native tools (calendar, files, shell, web, mail, browse and the rest) and their shared pieces |
| `RComputer`, `RComputerNative`, `CRickComputer` | The computer-use gate, ownership, the board and demos, and the C header for the Rust driver |
| `RApps` | App command lines: scripting-dictionary maps, generator, validator, runner |
| `RMCP` | MCP connections, OAuth, skills and the skill library |
| `RAgents` | Adapters for external coding agents (Claude Code and Codex) |
| `REngine`, `REngineWire`, `RTurn` | The background engine and its client and server, the keeper wire protocol, turn running |
| `RStore` | The SQLite store (GRDB) for conversations, attachments and the audit log, and the chat history files |
| `RSources` | Personal sources and the people and places graph |
| `RBrowser` | Rick's own browser and the `browse` tool |
| `RSync`, `RPhone`, `RLink` | iCloud sync records, the iPhone side of Mac handoff and approvals, the encrypted direct link |
| `RPower` | Stay-awake and lid helper protocol |
| `RCLI` | The `rick` command and `rick mcp serve` |
| `RDesign` | Design tokens, motion and glass. See [Design system](design-system.md) |

## Where to read next

- Chat, notch and pill behavior: [The notch and chat panel](notch-and-chat.md).
- How a turn runs and what a task is: [Delegate mode](delegate.md).
- How the driver is gated: [Computer use](computer-use.md) and [Approvals and the shell sandbox](approvals.md).
- What is stored where: [Rick home](rick-home.md), [Memory](memory.md), [Chat history files](history-mirror.md), [Personal sources](sources.md).
- The visual language: [Design system](design-system.md).
