# Rick on iPhone

The phone app is the `RickPhone` target (bundle id `com.rick.phone`, display name Rick). It imports `RCore` and `RLink` only and talks to Rick.app over the encrypted phone link.

## Build and test

    xcodegen generate
    xcodebuild test -project Rick.xcodeproj -scheme RickPhone -destination 'platform=iOS Simulator,name=<a simulator>' CODE_SIGNING_ALLOWED=NO

An unsigned simulator build cannot use the Keychain, so pairing on one needs ad hoc signing: add `CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual`. In a Debug build, the environment variables `RICK_PAIR` (a `rick://pair/` link) and `RICK_DRAFT` (text for the composer) let a simulator run skip typing.

## Pair

1. On the Mac, run `rick pair`. It prints a QR code and a `rick://pair/...` link, good for five minutes.
2. On the phone, scan the code, or paste the link, or open it (the phone registers the `rick` scheme).
3. Later connections use the Mac's key saved from that code. The phone keeps its own key and the Mac's key in the iOS Keychain.

`rick pair list` shows phones. `rick pair revoke <id>` removes one, and that phone then shows "Your Mac removed this phone".

## What works without any Apple setup

Same network (Bonjour `_rick._tcp`, then the addresses saved from the code): chat, tasks, live replies, approvals, widget cards, `@` mentions, stay-awake.

Live Activity: while the app is open and linked, it shows one activity on the Lock Screen and Dynamic Island for running tasks and the approval that runs out first. The buttons are Deny and Allow once, never "always allow". Allow asks for Face ID, Touch ID or the passcode first; Deny does not. A button press while the app is closed starts the app in the background, connects, answers, and hangs up, within 25 s; no answer means the Mac denies. With the app closed and no push, the activity goes stale after 10 minutes and says "Open Rick for the latest." It never claims to be current.

## Config steps that need your Apple account

These are not in the project, because an entitlement that needs a provisioning profile would stop an unsigned or development-signed build from launching.

- Phone signing: put `DEVELOPMENT_TEAM = <team id>` in `Config/Signing.local.xcconfig` (git-ignored).
- Alerts with the app closed: give `RickPhone` the Push Notifications capability (adds `aps-environment`), then on the Mac run `rick pair apns` with your `.p8` key, key id, team id and `com.rick.phone`.
- Live Activity updates from the Mac while the app is closed: the same capability and key. The Mac then sends `liveactivity` pushes (topic `com.rick.phone.push-type.liveactivity`) to the activity's token, or to the phone's push-to-start token when none is running. Until then `rick doctor` reports "phone alerts" as a warning and nothing is sent. The `RickWidgets` extension is signed with the same team as the app.
- Away from home (iCloud offer and answer, then STUN and a UDP punch): give both Rick.app and `RickPhone` the iCloud capability with CloudKit and the container `iCloud.com.rick.app`. Until then `rick doctor` reports "phone away from home" as a warning and the phone stays on the local network.
