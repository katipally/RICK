# Rick

A chat assistant that lives in your Mac's notch.

Rick is a native macOS 27 app. It answers with the one model you pick: Apple's on-device model, Apple's Private Cloud Compute, or your own API key for Claude, Gemini, OpenAI, MiniMax, OpenRouter or a custom server. It can also see and control other Mac apps, run longer jobs in the background, and keep working with an iPhone companion. There is no Rick account and no Rick server that reads your data.

```
 notch  -->  pill  -->  chat panel
   |           |             |
 hover     status +      model reply,
 or click  approvals     tools, memory
```

## Features

- Notch chat with a glass composer, streaming Markdown, attachments and a floating status pill.
- Bring your own model. Nothing is selected until you choose, and Rick never switches models on its own.
- Computer use: Rick reads and drives any Mac app through a built-in driver, and asks before anything risky.
- Hold-to-talk voice. Speech is recognized on your Mac.
- Delegate mode: hand over a long job, watch for changes, set reminders, and carry on.
- Local memory and optional personal sources (browser history, Messages, Mail, places), indexed on your Mac.
- Skills and MCP servers, plus a `rick` command line tool that can also act as an MCP server.
- Shell commands run in a macOS Seatbelt sandbox by default, behind approval cards.
- iPhone companion synced through iCloud and a direct link, with no server in between.

## Requirements

- macOS 27 and Xcode 27 or later
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- A Rust toolchain, because the computer-use driver in `Driver/` is built with `cargo` as part of the Xcode build
- A signing certificate in your keychain (Apple Development or Developer ID)

Apple Intelligence is optional. Without it, connect a cloud provider with your own key.

## Quick start

From the repository root:

```sh
./scripts/install.sh
```

This builds Rick, replaces `/Applications/Rick.app` and opens it. The first launch opens **Set Up Rick**. Start at login and the `rick` command wait for your yes.

For development, `./scripts/dev.sh` runs a Debug build with live logs, and `./scripts/xcode.sh` opens the project in Xcode.

Without a certificate, ad hoc signing is an explicit opt-in. Privacy grants then reset on every rebuild:

```sh
RICK_ALLOW_ADHOC_SIGNING=1 ./scripts/install.sh
```

## Documentation

Everything else lives in [docs/](docs/).

**Use Rick**

- [Getting started](docs/getting-started.md): requirements, install, signing and first launch
- [Features](docs/features.md): a map of what Rick does
- [Settings tour](docs/settings.md): General, Voice and Privacy tabs
- [Brains and models](docs/brains.md): providers, limits, usage and web search
- [The notch and chat panel](docs/notch-and-chat.md): notch, pill, attachments and chats
- [Voice](docs/voice.md): hold to talk and spoken replies
- [Computer use](docs/computer-use.md): the driver, screen context, board and walkthrough
- [Approvals and the shell sandbox](docs/approvals.md): when Rick asks and how commands are contained
- [Tools](docs/tools.md): native tools, system controls, scheduling, watches and app command lines
- [Browser](docs/browser.md): Rick's browser, your Safari and your own browser
- [iPhone and staying reachable](docs/iphone.md): the companion, keep awake, Always on and Tailscale
- [Command line](docs/command-line.md): the `rick` command
- [Troubleshooting](docs/troubleshooting.md): permissions, signing and build problems

**Deep dives**

- [Delegate mode](docs/delegate.md): background tasks, crews, take over, Sentinel and the sandbox
- [Memory](docs/memory.md): facts, the learner and the Memory screen
- [Proactive](docs/proactive.md): suggestions, reminders, promises and the brief
- [Personal sources](docs/sources.md): what each source reads and how it is kept
- [Skills and MCP](docs/skills-and-mcp.md): skill format, MCP servers and OAuth
- [Rick and Siri](docs/siri.md): App Intents, Shortcuts and Spotlight
- [Chat history files](docs/history-mirror.md): the readable JSONL copy of every chat
- [Rick home](docs/rick-home.md): the `~/.rick` folder and settings files

**Build and contribute**

- [Architecture](docs/architecture.md): component map and folder layout
- [Development](docs/development.md): signing, scripts, Rust driver, tests, translations and benchmark
- [Forking](docs/forking.md): build under your own Apple account, with your own bundle IDs and team
- [Releasing](docs/releasing.md): Developer ID, notarization and the Sparkle appcast
- [Design system](docs/design-system.md): tokens, motion and components
- [Driver README](Driver/README.md): the Rust computer-use driver
- [Benchmark README](evals/README.md): the task benchmark

**Legal**

- [What leaves your Mac](docs/privacy.md): the privacy statement
- [License](LICENSE): Apache-2.0
- [Third-party notices](THIRD_PARTY_NOTICES.md)

## Privacy

Rick runs on your Mac and bundles no analytics or ads. Your messages go only to the model you choose, using your own key, or stay on the Mac with Apple's on-device model. [docs/privacy.md](docs/privacy.md) lists every kind of data that can leave your Mac and how to turn each off.

## Contributing

Issues and pull requests are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) first, and follow the [Code of Conduct](CODE_OF_CONDUCT.md). Build instructions, the test commands and the rules for touching the driver, settings and strings are in [docs/development.md](docs/development.md).

Security: report vulnerabilities privately as described in [SECURITY.md](SECURITY.md), never in a public issue.

## License

Rick is licensed under the [Apache License 2.0](LICENSE). The computer-use driver in `Driver/` is a fork of [trycua/cua](https://github.com/trycua/cua) and stays under its [MIT license](Driver/LICENSE.md). Rick includes code derived from other projects, listed with their licenses in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

**No warranty and privacy.** Rick is provided "as is", without warranties or conditions of any kind, and the authors are not liable for what it does on your Mac or with your accounts. Rick can run commands and drive other apps when you approve it, so read each approval card. There is no Rick account and no Rick server that reads your data. [docs/privacy.md](docs/privacy.md) lists everything that can leave your Mac.
