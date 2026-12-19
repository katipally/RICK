# Getting started

Build Rick from source, install it and open it for the first time.

```
 clone --> install prerequisites --> ./scripts/install.sh --> /Applications/Rick.app --> Set Up Rick
```

## Requirements

- macOS 27. The deployment target in `project.yml` and `Packages/RickKit/Package.swift` is 27.0.
- Xcode 27 or later.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). `Rick.xcodeproj` is generated from `project.yml`.
- A Rust toolchain. Building Rick compiles the computer-use driver in `Driver/` through `scripts/build-driver.sh`, which runs `cargo build`. `Driver/rust-toolchain.toml` pins channel 1.97.1 with the minimal profile and `rustfmt`. The script looks for `cargo` in `~/.cargo/bin`, `/opt/homebrew/bin` and the system paths.
- A code signing certificate (Apple Development, or Developer ID) in your keychain. Ad hoc signing is an explicit opt-in, see below.
- Apple Intelligence is optional. Without it, pick a cloud provider with your own key (see [Brains and models](brains.md)).

## Install

This is the whole install:

```sh
./scripts/install.sh
```

It builds, quits a running Rick, replaces `/Applications/Rick.app` and opens it once. Start at login and the `rick` command wait for your yes in setup or Settings (see [Command line](command-line.md)). `scripts/build.sh` alone builds and signs `dist/Rick.app` without installing it.

## Run from source

`./scripts/dev.sh` builds Debug into `.build-dev`, runs it alone (the installed copy is stopped, not changed) and streams stdout, stderr and `os_log` in the terminal; Ctrl-C quits it. `./scripts/clean.sh` removes the app, build output, caches and all of Rick's data (`--dry-run` lists first, `--keep-data` spares your data, `--reset-permissions` also resets privacy grants). Both use `scripts/stop-rick.sh`, which quits every running Rick and unloads its launchd job.

Start Xcode with `./scripts/xcode.sh` and run the **Rick** scheme. It writes the local signing selection and runs `xcodegen generate` first.

## Signing

`scripts/build.sh` and `scripts/dev.sh` call `scripts/configure-signing.sh`, which picks one certificate and saves it in the ignored `Config/Signing.local.xcconfig`.

- It uses `RICK_SIGNING_IDENTITY` when set. The value is a 40-character certificate fingerprint (`security find-identity -v -p codesigning`) or `-` for ad hoc.
- Otherwise it takes your one Apple Development certificate, or your one Developer ID Application certificate. With several of a kind, the script stops and asks you to set `RICK_SIGNING_IDENTITY`.
- With no certificate visible the build stops. Ad hoc signing needs an explicit opt-in: `RICK_SIGNING_IDENTITY=-`, or `RICK_ALLOW_ADHOC_SIGNING=1` when no certificate is visible.

```sh
RICK_ALLOW_ADHOC_SIGNING=1 ./scripts/install.sh
```

An ad hoc build changes its code identity on every rebuild, so macOS privacy grants (Accessibility, Screen Recording) stop matching and you grant them again each time. A certificate keeps them. Entitlements, provisioning profiles and the details are in [Development](development.md#signing-and-the-project).

## First launch

Hover over or click the notch, or choose **Open Rick** from the **Rick** menu. The notch also opens by itself once an answer is finished (see [The chat panel](notch-and-chat.md)); approvals and errors show in the pill below the closed notch. Displays without a physical notch get a compact notch at the top center.

The first launch of a fresh install opens **Set Up Rick** (`App/Onboarding`), the notch opened on setup in place of its tabs, with seven steps: Meet Rick, where Rick thinks (this Mac, or a cloud provider and key through the same connect flow as Settings → Brain; Continue opens only once the picked model answers a short test), **Tell Rick what you are looking at?** (exactly what a message carries and where it goes, with **Allow** and **Not now** and neither chosen for you; it sets `front_context`), optional permissions (Microphone, Accessibility, Screen Recording, Automation, Calendar, Reminders and Contacts, each with its live status, an **Allow…** button or a link to its System Settings pane, and a refresh when you come back to Rick), **Talk to Rick** (the push-to-talk key with the live Microphone and Accessibility rows, and Rick's voice download with progress, Cancel and Retry), **Fit Rick into your Mac** (Start Rick at login, and Install the rick command line tool; each waits for a yes) and one real first message. Every step but the context question can be skipped, and closing setup skips that too, leaving it off. A pane opened from setup steps the notch aside and setup comes back on the same step when you switch to another app; a quit or crash part way, such as the relaunch Screen Recording asks for, resumes on the step you were on. The notch stays open until setup is finished or skipped. Finishing or skipping saves `onboarding_completed` in `~/.rick/settings.json`, so it does not open again by itself; an install that already has a provider, a saved key or any chat is marked finished without showing it. Reopen it from the **Rick** menu bar item (**Set Up Rick…**) or Settings → General → Advanced → Set up Rick.

## Next

- [Features](features.md): what Rick does.
- [Settings tour](settings.md): what each Settings tab controls.
- [Command line](command-line.md): the `rick` command.
- [Troubleshooting](troubleshooting.md): permissions and build problems.
