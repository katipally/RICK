# Forking and building under your own Apple account

Rick's identifiers (bundle IDs, iCloud container, app group, Keychain group, team ID) belong to the original maintainer's Apple account. A fork cannot sign with them. This page lists every place they live and what to change.

```
 fork --> replace team ID + bundle IDs --> rename launchd plists --> xcodegen --> Apple portal setup --> build
```

These steps come from reading the repo. The replacement commands were run on a scratch copy and `xcodegen generate` accepted the result, but no fork has been built, signed and shipped from them.

## Do you need to change anything

- **Just running it for yourself.** You may not. [Getting started](getting-started.md) builds with whatever certificate you have, or with `RICK_ALLOW_ADHOC_SIGNING=1`. iCloud, push and the shared Keychain group are restricted entitlements: without a matching provisioning profile Rick launches without CloudKit (see [Development](development.md#signing-and-the-project)). iCloud sync with the iPhone app needs them.
- **Full fork** with iCloud sync, the iPhone app, or your own releases. Do everything below.

## Where the identifiers live

Values to replace: team ID `A9P2388PHM`, and the bundle ID prefix `com.katipally.rick`. The iCloud container, app group and Keychain group are all built from that prefix.

| What | Value | Where |
| --- | --- | --- |
| Team ID | `A9P2388PHM` | `Config/Build.xcconfig` (`RICK_TEAM_ID`, read by every `DEVELOPMENT_TEAM` in `project.yml` and by `App/Info.plist`), `App/Rick-Provisioned.entitlements` (three times), `Packages/RickKit/Tests/REngineTests/PeerTests.swift` |
| Bundle ID prefix | `com.katipally.rick` | `project.yml` (`bundleIdPrefix` and each `PRODUCT_BUNDLE_IDENTIFIER`), plus string literals across `App/`, `Packages/RickKit/`, `LidHelper/`, `iOS*/`, `Extension/background.js`, `scripts/` and tests |
| Mac targets | `com.katipally.rick`, `.cli`, `.keeper`, `.lidhelper` | `project.yml`; `scripts/sign-bundle.sh` and `scripts/release.sh` pin the `.cli`, `.keeper` and `.lidhelper` identifiers |
| iOS targets | `com.katipally.rick.ios`, `.share`, `.widgets`, `.notify`, `.notifyservice`, `.uitests`; test bundle `com.katipally.rick.tests` | `project.yml`, `iOS/Info.plist` (URL name, background task IDs, shortcut types) |
| iCloud container | `iCloud.com.katipally.rick` | `project.yml` (iOS entitlements), `App/Rick-Provisioned.entitlements`, `Packages/RickKit/Sources/RSync/Contracts.swift` |
| App group | `group.com.katipally.rick` | `project.yml` (share, notify and notify service targets), `iOS/Rick.entitlements`, `iOSShare/RickShare.entitlements`, `iOSNotify/RickNotify.entitlements`, `iOSNotifyService/RickNotifyService.entitlements`, `iOSShared/ShareInbox.swift` |
| Keychain group | `<team>.com.katipally.rick.shared` | `project.yml`, `App/Info.plist` and `iOS/Info.plist` (`RickKeychainGroup`), `App/Rick-Provisioned.entitlements`, `iOS/Rick.entitlements` |
| Launch plists | `Config/LaunchAgents/com.katipally.rick.engine.plist`, `com.katipally.rick.keeper.plist`, `Config/LaunchDaemons/com.katipally.rick.lidhelper.plist` | The file name must equal the `Label` inside. Also named in `project.yml` and loaded by label in `App/Core/LoginItem.swift`, `KeeperControl.swift` and `LidHelperControl.swift`; the lid helper's Mach service and its associated bundle ID are inside its plist |
| URL schemes | scheme `rick`, URL names `com.katipally.rick` (Mac) and `com.katipally.rick.ios` | `App/Info.plist`, `iOS/Info.plist`. The scheme is not tied to your bundle ID and can stay; the URL names follow it |
| Browser native host | `com.katipally.rick.browser` | `Extension/background.js`, `Packages/RickKit/Sources/RTools/ExtensionHost.swift` |
| Sparkle updates | `RICK_APPCAST_URL`, `RICK_SPARKLE_PUBLIC_KEY` | No placeholder in tracked files. Both are empty by default and come from your gitignored `Config/Release.local.xcconfig`, which `project.yml` writes into `SUFeedURL` and `SUPublicEDKey` |
| Maintenance scripts | the same IDs, some as regexes with escaped dots | `scripts/clean.sh`, `scripts/stop-rick.sh`, `scripts/dev.sh`, `scripts/install.sh`, `scripts/ios-seed.sh`, the fixture scripts |

The CloudKit schema is `Config/CloudKit/schema.ckdb`. It has no identifiers in it, but it must be imported into your own container.

## Steps

1. **Pick your values.** A bundle ID prefix you control, such as `com.example.rick`, and your 10-character team ID from your Apple Developer account.

2. **Replace the team ID and the prefix.** From the repository root, on a clean checkout:

   ```sh
   git grep -lIz 'A9P2388PHM' -- . ':!docs/forking.md' | xargs -0 sed -i '' 's/A9P2388PHM/YOURTEAMID/g'
   git grep -lIz 'com\.katipally\.rick' -- . ':!docs/forking.md' | xargs -0 sed -i '' 's/com\.katipally\.rick/com.example.rick/g'
   ```

   This is the macOS `sed`. Run each `git grep -lI` without the pipe first to see the files it will touch. The pathspec keeps this page from rewriting itself. Two scripts also write the ID with escaped dots inside regexes, which the second command does not match: edit `com\.katipally\.rick` by hand in `scripts/clean.sh` and `scripts/stop-rick.sh`.

3. **Rename the launchd plists** so each file name equals its label:

   ```sh
   for f in Config/LaunchAgents/com.katipally.rick.*.plist Config/LaunchDaemons/com.katipally.rick.*.plist; do
     mv "$f" "${f//com.katipally.rick/com.example.rick}"
   done
   ```

   Run this under `zsh` or `bash`. Step 2 already updated the paths inside `project.yml`.

4. **Check nothing was missed:**

   ```sh
   git grep -n 'katipally\|A9P2388PHM' -- . ':!docs/forking.md'
   ```

   What is left should be the escaped-dot lines in the two scripts from step 2 (until you edit them), the GitHub URLs and the copyright line in `LICENSE`.

5. **Regenerate the project** with `xcodegen generate`, or run `./scripts/xcode.sh`.

6. **Set up the Apple side** in your developer account:
   - Register the App IDs for the bundle IDs listed above that you will build.
   - Enable iCloud (CloudKit), App Groups and the shared Keychain group on them. The iOS targets sign Automatically, so Xcode creates their profiles once the team and IDs are right.
   - Register the app group `group.<your prefix>` and the iCloud container `iCloud.<your prefix>`.
   - Import `Config/CloudKit/schema.ckdb` into the container's Development environment. `xcrun cktool import-schema` does this, and `xcrun cktool --help` shows the flags. Deploy it to Production before a release build uses it.
   - For the Mac app, install a development or Developer ID provisioning profile for your app ID in Xcode's profiles folder. `scripts/app-profile.py` finds it by certificate, Mac and expiry and `scripts/sign-bundle.sh` embeds it. With none, Rick builds but has no iCloud.

7. **Build and install** with `./scripts/install.sh`. Signing choice is in `scripts/configure-signing.sh`: it uses `RICK_SIGNING_IDENTITY` if set, otherwise your one Apple Development or Developer ID Application certificate. With no certificate, `RICK_ALLOW_ADHOC_SIGNING=1` is an explicit opt-in, and privacy grants reset on every rebuild.

## Shipping your own releases

Follow [Releasing](releasing.md), with your values in the gitignored `Config/Release.local.xcconfig`.

- Generate your own Sparkle key pair with `generate_keys`, and host your own `appcast.xml` and DMG. Do not reuse anyone else's feed URL or public key.
- `scripts/release.sh` stops while an unfilled placeholder marker remains (the marker is set by `placeholder` in that script). Nothing in the source holds one today. The Send diagnostics report opens `https://github.com/katipally/RICK/issues/new` from `App/Views/DiagnosticsReport.swift`, so point `newIssue` at your own repository.
- Optional: to sign in to MCP servers with a hosted client ID document, host your own copy of `docs/oauth/client-metadata.json` and set `RickMCPClientMetadataURL` in the Info.plist. The file's `YOUR-HOST` is that placeholder and does not need a value unless you want this. Details are in [Skills and MCP](skills-and-mcp.md#oauth).

## Keeping a fork current

Do the replacement again after you pull upstream changes, or keep it as a single commit you rebase. Do not send these identifier changes back in a pull request (see [CONTRIBUTING.md](../CONTRIBUTING.md)).
