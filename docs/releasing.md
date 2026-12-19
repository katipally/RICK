# Releasing

`./scripts/release.sh` archives Release, exports for Developer ID, signs inside out (Sparkle's components, then the `rick` command, then the app, never `--deep`), checks that the `rick` command satisfies the engine's same-team requirement, notarizes and staples the app, builds `dist/updates/Rick-<version>.dmg` (with an `/Applications` link), notarizes and staples that, and adds it to `dist/updates/appcast.xml`, signed with your Sparkle EdDSA key. It stops before building when anything below is missing. Each release needs a higher `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml`; Sparkle compares the build number.

`release.sh` also refuses to build while any unfilled placeholder marker (the one named by `placeholder` in the script) remains in the app sources or in the documents under `docs/`. Nothing in the source holds one today.

## One-time setup

1. Install a **Developer ID Application** certificate (`security find-identity -v -p codesigning`).
2. Store notary credentials: `xcrun notarytool store-credentials rick-notary --apple-id <id> --team-id <team>`, then `export RICK_NOTARY_PROFILE=rick-notary`.
3. Generate the update key: build once so Sparkle's tools are fetched, then run `build/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys`. It keeps the private key in your login keychain and prints the public key. Back it up with `generate_keys -x <file>`.
4. Create the gitignored `Config/Release.local.xcconfig` (variables are described in `Config/Release.xcconfig`; write `//` as `/$()/`):

   ```
   DEVELOPMENT_TEAM = ABCDE12345
   RICK_DISTRIBUTION_IDENTITY = Developer ID Application: Your Name (ABCDE12345)
   RICK_APPCAST_URL = https:/$()/updates.example.com/rick/appcast.xml
   RICK_SPARKLE_PUBLIC_KEY = <public key from generate_keys>
   ```
5. Host `appcast.xml` and the DMG over HTTPS. The DMG is expected beside the appcast unless `RICK_DOWNLOAD_URL_PREFIX` names another folder. Keep `dist/updates` between releases; the appcast lists earlier versions from it.

Builds without these values (every `build.sh` or Xcode build) have no updater: the Info.plist keys `SUFeedURL` and `SUPublicEDKey` are empty and Rick shows no update item. Installed releases ask on the second launch whether to check automatically, and **Check for Updates…** is in the **Rick** menu bar item, **Rick Tools** and Settings → General. The engine accepts only clients signed by its own team, so the app and the `rick` command must share one team; `release.sh` checks this.
