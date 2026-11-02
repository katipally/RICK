# Rick on iPhone

The phone app is the `RickPhone` target (bundle id `com.rick.phone`, display name Rick). It imports `RCore` and `RLink` only and talks to Rick.app over the encrypted phone link.

## Build and test

    xcodegen generate
    xcodebuild test -project Rick.xcodeproj -scheme RickPhone -destination 'platform=iOS Simulator,name=<a simulator>' CODE_SIGNING_ALLOWED=NO

An unsigned simulator build cannot use the Keychain, so pairing on one needs ad hoc signing: add `CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual`. In a Debug build, the environment variables `RICK_PAIR` (a `rick://pair/` link, with `RICK_REPAIR` to replace a Mac already paired), `RICK_SEND` (a message to send), `RICK_DICTATE` (`waves` or `denied`), `RICK_ACTIVITY_PREVIEW` (`ask` or `run`) and `RICK_DRAFT` (text for the composer) let a simulator run skip typing.

## Pair

1. On the Mac, run `rick pair`. It prints a QR code and a `rick://pair/...` link, good for five minutes.
2. On the phone, scan the code, or paste the link, or open it (the phone registers the `rick` scheme).
3. Later connections use the Mac's key saved from that code. The phone keeps its own key and the Mac's key in the iOS Keychain.

`rick pair list` shows phones. `rick pair revoke <id>` removes one, and that phone then shows "Your Mac removed this phone".

## What works without any Apple setup

Same network (Bonjour `_rick._tcp`, then the addresses saved from the code): chat, tasks, live replies, Steer on a running task (adds a message after its current step), approvals, widget cards, `@` mentions, stay-awake.

Offline outbox: a message written while the Mac cannot be reached is kept (in the Keychain, up to 20), shown as "Waiting for your Mac" with a Cancel, and sent in order when the link returns. Each carries a key; the Mac starts a task once per key, even across a Mac restart, so a retry after a lost answer cannot run the task twice.

`@` list: Files, Skills, Attachments, Apps, People, Photos and Windows. The Mac sends names and the text each row types, never contents. A person is a name only. A group the Mac has no permission for (Contacts, Photos, Screen Recording) is left out, since the phone cannot grant it.

Hold to talk: hold the mic beside the composer, speak, let go, and the words go into the composer. Recognition runs on the phone; the microphone is asked for the first time you hold the mic. While you hold you see waves only. Slide left before letting go to cancel. On an approval card, "Read it to me" speaks the action; then hold the mic and say confirm or deny. Anything but a clear confirm after a complete read-back is a deny, and the card's buttons always work.

Watching the screen: while the phone watches, the Mac shows a red badge "Your iPhone is watching this screen" at the top of the screen, besides the macOS recording dot. The Mac stops it by itself after 10 minutes (`LinkServer.watchLimit`) unless the phone asks again with a tap on Watch again, and as soon as Screen Recording is turned off or the capture dies; the badge goes away on every one of those and the phone says which. Taking over the Mac from the phone is not built.

Live Activity: while the app is open and linked, it shows one activity on the Lock Screen and Dynamic Island for running tasks and the approval that runs out first. The buttons are Deny and Allow once, never "always allow". Allow asks for Face ID, Touch ID or the passcode first; Deny does not. A button press while the app is closed starts the app in the background, connects, answers, and hangs up, within 25 s; no answer means the Mac denies. With the app closed and no push, the activity goes stale after 10 minutes and says "Open Rick for the latest." It never claims to be current.

## Config steps that need your Apple account

These are not in the project, because an entitlement that needs a provisioning profile would stop an unsigned or development-signed build from launching.

- Phone signing: put `DEVELOPMENT_TEAM = <team id>` in `Config/Signing.local.xcconfig` (git-ignored).
- Alerts with the app closed: give `RickPhone` the Push Notifications capability (adds `aps-environment`), then on the Mac run `rick pair apns` with your `.p8` key, key id, team id and `com.rick.phone`.
- Live Activity updates from the Mac while the app is closed: the same capability and key. The Mac then sends `liveactivity` pushes (topic `com.rick.phone.push-type.liveactivity`) to the activity's token, or to the phone's push-to-start token when none is running. Until then `rick doctor` reports "phone alerts" as a warning and nothing is sent. The `RickWidgets` extension is signed with the same team as the app.
- Away from home: give both Rick.app and `RickPhone` the iCloud capability with CloudKit and the container `iCloud.com.rick.app`, signed into the same Apple account. Nothing else in the code changes; see the next section. Until then `rick doctor` reports "phone away from home" as "iCloud not configured (LAN only)" and the phone stays on the local network.

## Away from home

The code for it is complete and switches on by itself when a build carries the iCloud container. The phone always tries the local network first (saved addresses, then Bonjour). Only if the Mac is not found there, and the phone's build has the container and an iCloud account, it makes one bounded attempt:

1. The phone gathers its public address with STUN, makes a certificate for this meeting, and leaves an offer (address candidates, a nonce, the certificate's fingerprint) in your private iCloud database. Fields that describe where it is are encrypted.
2. The Mac looks for offers every 10 s, but only while a phone is paired and an iCloud account is signed in. It answers an offer from a paired phone for this Mac, once: its own candidates, the same nonce, and the fingerprint of its own fresh certificate.
3. Both sides send UDP probes proved with the nonce until the path works both ways, then open a QUIC stream from the same port. Each side presents its certificate and refuses a peer whose certificate is not the one named in the other's record, so a stranger is turned away in the TLS handshake. Then the same handshake as on the local network runs inside the stream, and the phone gets the same commands.

The attempt is limited to 20 s on the phone (the Lock Screen buttons wait 25 s for a link in all) and 25 s on the Mac, and is not retried within itself. The phone's normal reconnect loop starts a new one with its usual back-off. The chip in the app says "Same Wi-Fi", "Direct" or "Offline"; a direct address is never saved. A Mac or phone behind a symmetric NAT with no IPv6 cannot be punched, and the phone then says "Offline" as before. Without push (see above) the Mac finds an offer on its 10 s poll, so a first connection away from home can take up to about 15 s.

`rick doctor` shows one line for it: "iCloud not configured (LAN only)", "iCloud ready", or why the account cannot be used (not signed in, restricted, or the error).

Not built: the Mac does not publish its calling card to iCloud, and a new phone can still only pair over the local network with a code.
