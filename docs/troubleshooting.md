# Troubleshooting

## First checks

- Run `rick doctor`. It reports the running copy, the background driver, what is blocked and what Rick found installed.
- **Rick Tools → Check Computer Access…** runs the same read-only permission diagnostic. It does not request grants, capture pixels or send input.
- Logs: `~/.rick/logs/rick.log` (rotates to `rick.log.1` past about 5 MB), `~/.rick/logs/computer.log` for the driver, and macOS crash and hang reports in `~/.rick/logs/diagnostics/`. See [Rick home](rick-home.md).

## Privacy grants vanish after a rebuild

If Accessibility or Screen Recording grants vanish after a rebuild, the build was ad hoc. `codesign -dv dist/Rick.app` shows `Signature=adhoc`, and `Config/Signing.local.xcconfig` holds `RICK_SIGNING_IDENTITY = -`. Run `./scripts/configure-signing.sh` to write your certificate's fingerprint there, rebuild, and grant both permissions once more; grants then survive rebuilds because the bundle ID stays `com.katipally.rick` and the designated requirement names the certificate.

## Build and install

- `error: xcodegen is not installed (brew install xcodegen).` Install XcodeGen.
- `Multiple signing identities available. Set RICK_SIGNING_IDENTITY ...` Set `RICK_SIGNING_IDENTITY` to the fingerprint of the certificate you use for Rick.
- `No signing identity is visible.` Run from a normal terminal with Keychain access, set `RICK_SIGNING_IDENTITY`, or opt in to a temporary ad hoc build with `RICK_ALLOW_ADHOC_SIGNING=1`, which can invalidate privacy grants.
- `error: Rick did not quit.` from `install.sh`: quit Rick from its menu bar icon and run the script again. `./scripts/stop-rick.sh` quits every running Rick and unloads its launchd job.
- `error: Packages/RickKit/Sources/CRickComputer/include/rick_computer.h differs from Driver/include/rick_computer.h`: copy the driver's header over the package copy. See [Development](development.md#rust-driver).
- To start over, `./scripts/clean.sh --dry-run` lists what it would remove. See [Getting started](getting-started.md) and [Development](development.md#scripts).

## Permissions

- **Microphone** is asked for the first time you dictate. If it was denied, the notch says so and **Settings → Privacy** links to System Settings > Privacy & Security > Microphone. See [Voice](voice.md).
- **Accessibility** is optional for hold to talk, required for computer use. **Screen Recording** is required for screenshots. **Settings → Privacy → System access** shows live status for each permission with **Allow…** and **Open Settings**. When a call needs a missing grant, the tool returns one short message naming it.
- When a script or app command returns `automation_not_granted`, the pill shows **Allow Rick to control <app>**. See [Tools](tools.md).
- If Safari says "Safari needs one setting for Rick", see [Browser](browser.md).

## The model

- Apple's model needs a compatible Mac with Apple Intelligence on and the model ready. Settings → Brain → This Mac explains disabled, ineligible, downloading and unknown states. See [Brains and models](brains.md).
- Apple's Private Cloud Compute needs an entitlement Apple grants on request. A build without it is refused and Rick answers on this Mac instead.
- When the selected model fails, the error names it and offers Retry, Open Settings or New chat. Rick never switches models on its own.

## Settings file

An invalid edit to `~/.rick/settings.json` or `mcp.json` keeps the last good version, shows the error in Settings and leaves your file alone until it parses again. See [Rick home](rick-home.md).

## Quitting

A Mac with **Always on** reopens Rick within a few minutes of it going away. To quit Rick for good, turn **Always on** off first. See [iPhone and staying reachable](iphone.md).

## Console noise from macOS

The `linkd.autoShortcut` / Cocoa 4097 messages describe a failed connection to a macOS service, not a compiler failure. Rick declares its App Intents in `App/Intents` and makes no custom registration calls. `NSViewBridgeErrorCanceled` explicitly says it is benign unless unexpected; investigate it if a system picker or remote view actually fails. These diagnostics are not hidden with global logging flags, and a successful build does not establish that the OS services are healthy.
