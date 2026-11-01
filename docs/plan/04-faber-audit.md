# Faber iPhone-to-Mac link: code audit for Rick

Read-only. Nothing in the Faber folders was edited, built or run. All paths below are relative to /Users/yashwanthreddy/Desktop/Faber unless stated. Audit date 2026-11-01.

```
 Candidates found on Desktop
 ---------------------------
 Faber/       main repo, 9.8G (mostly build output), 439 commits, git dir, dirty tree (7 modified UI files)
 Faber-ade/   20M, a git WORKTREE of Faber (.git file points to Faber/.git/worktrees/Faber-ade), older snapshot,
              same layout and same Direct/ and Relay/ folders. Audited Faber (newer). Not diffed in depth.
 TEST/.faber, Resume/.faber   only .faber state dirs, no code.
```

Legend: [V] verified in code, [I] inferred, [N] not covered.

---

## 0. Headline findings (read this first)

```
 Phone                                                        Mac
 -----                                                        ---
  Bonjour _faber._tcp  ------------- same Wi-Fi TCP ---------> NWListener (TCP, random port)
  (NWBrowser)                      custom E2E crypto in stream
      |
      | off-LAN: UDP hole punch + QUIC, rendezvous via iCloud
      |   phone writes Offer (CloudKit)  --->  Mac polls/wakes on silent push, writes Answer
      |   both do STUN (Google, Cloudflare), punch, then QUIC stream, same E2E crypto inside
      |
      | alerts while app closed: Mac -> APNs directly (own .p8 key, no server) -> phone
```

1. The owner's description is accurate, with two corrections. [V]
   - Off-LAN direct is real code (STUN + UDP hole punch + QUIC), not Tailscale. Tailscale is only an optional extra address kind (CompanionServer.swift:223, Packages/FaberCompanion/.../Pairing.swift:39). [V]
   - Alerts do NOT use CloudKit. They go Mac to Apple APNs directly, signed with the owner's own APNs .p8 key stored in the Keychain. No Faber server is involved (App/Companion/LiveActivityPusher.swift:7, docs/companion-setup.md:101-105). iCloud carries only pairing, the offer/answer rendezvous, and the phone's push tokens. [V]
2. It needs an iOS app, an Apple Developer team, a CloudKit container, push entitlement, and an APNs key. The Mac side is not sandboxed (Scripts/Faber.entitlements has no app-sandbox key), so no network entitlements are needed on the Mac. [V]
3. The direct (off-LAN) path is only unit-tested over loopback (DirectTests.swift:347 "Direct loopback"). Whether it works across real carrier NATs in the field is not proven by anything in the repo. [V for tests, I for field behavior]
4. "Live screen" in Faber is a terminal cell grid (text rows plus style runs, diffed), not pixels. Rick's possible live screen view would need a new video/image channel. [V]
5. Reuse is high for crypto, framing, relay, punch, QUIC, push, and approval flows. Rick needs a new command/snapshot vocabulary and an iOS app. Effort L overall, M for the transport/pairing core alone.

---

## 1. Stack, platforms, targets

[V] Native Swift, Swift tools 6.2, macOS 27.0 and iOS 27.0 deployment (project.yml:4-6; Packages/FaberCompanion/Package.swift:6). XcodeGen project (project.yml).

| Target | Platform | Bundle id | project.yml |
| --- | --- | --- | --- |
| Faber | macOS app | dev.faber.app | :63, :226 |
| FaberMobile | iOS app | dev.faber.app.mobile | :246, :294 |
| FaberWidgets | iOS Live Activity ext | dev.faber.app.mobile.widgets | :306, :332 |
| FaberNotify | iOS notification service ext | dev.faber.app.mobile.notify | :341, :363 |

Link-relevant modules:
- Packages/FaberCompanion (7.7k lines incl. tests): shared wire, crypto, framing, relay records, direct/punch/QUIC, push builders. Used by both Mac and iPhone. No third-party deps, only CryptoKit, Network, CloudKit, Security.
- App/Companion (Mac): CompanionServer.swift (414), CompanionLink.swift (272), CompanionRelay.swift (386), CompanionDirect.swift (59), LiveActivityPusher.swift (378), plus AppModel+Companion*.swift glue that maps commands to the Mac app.
- Mobile/Connection (iPhone): CompanionClient.swift (364), Link.swift (124), MacDirectory.swift (96), DirectUpgrade.swift (168), PhoneCloud.swift (202), Vault.swift (76); Mobile/Store/AppStore.swift (1008) is the brain.
- Unrelated: supabase/ is only opt-in usage counters and crash email (supabase/README.md:3). Not in the link. [V]

## 2. Local path

- Discovery [V]: Mac advertises `_faber._tcp` via `NWListener.service` with TXT `id=<macID>` (CompanionServer.swift:24, :156). Phone uses `NWBrowser(for: .bonjourWithTXTRecord(type: "_faber._tcp"...), using: .tcp)` (Mobile/Connection/MacDirectory.swift:72), foreground only (comment at :69, `directory.stop()` in AppStore.sceneBackground :660-667). No MultipeerConnectivity anywhere.
- Fallbacks [V]: stored endpoints from iCloud Mac record and the pairing QR (hostname plus LAN IPv4, optional Tailscale 100.64/10 address), and a manually typed address (MacDirectory.swift:47-67, CompanionServer.swift:213-262). Tailscale detection scans `utun` interfaces (CompanionServer.swift:231).
- Transport [V]: plain TCP, no TLS (`NWParameters(tls: nil, tcp:)`, noDelay, keepalive idle 30 s) (CompanionServer.swift:148-153; phone Link.swift:14-21, keepalive 20 s, connect timeout 6 s). Port is OS-chosen, remembered across restarts via `preferred`/`onBound` (CompanionServer.swift:108-190). Confidentiality comes from the app-layer handshake (section 5).
- Framing [V]: 4-byte big-endian length then payload. Handshake frames capped at 4 KB, post-auth at 4 MB (Frame.swift:6-7, decoder Frame.swift:18-39). Messages are JSON (`Wire` encoder with ms dates, Wire.swift:375-393), sealed per frame.
- Limits [V]: max 16 links, max 8 unauthenticated (oldest evicted), handshake timeout 10 s, silence timeout 45 s (CompanionServer.swift:25-26, :193-203; CompanionLink.swift:8-9).
- Local Network permission [V]:
  - iPhone Info.plist has `NSLocalNetworkUsageDescription` and `NSBonjourServices = [_faber._tcp]` (Mobile/Info.plist:40-47). Denial is detected as `NWError.dns(-65570)` on browse or connect (MacDirectory.swift:8, :75; CompanionClient.swift:256-264) and surfaced as state `.localNetworkOff` with a Settings message.
  - Mac Info.plist has the same two keys (App/Info.plist:108-117). Mac has a probe that browses its own service to read grant state, because macOS has no query API (App/Onboarding/LocalNetworkProbe.swift:5-43).
- Mac wake and network change [V]: listener restarts on `didWakeNotification` (CompanionServer.swift:120); `NWPathMonitor` refreshes advertised endpoints (:123-126, :213-228).

## 3. Direct path off-LAN

[V] Yes, real code. Not LAN-only, not Tailscale-dependent, no relay server of Faber's.

Mechanism (files under Packages/FaberCompanion/Sources/FaberCompanion/Direct/):
- STUN (Stun.swift:11): Google `stun.l.google.com:19302` and `stun.cloudflare.com:3478`, RFC 5389 binding requests over the same UDP sockets later used for punching. Two servers, so NAT type is classified `consistent` or `symmetric` (Candidate.swift:67-79).
- Candidates (Candidate.swift): host and mapped addresses, IPv6 preferred over IPv4, IPv6 must be global unicast 2000::/3 (isRoutable :38-43), max 8 candidates. `Gathering.canPunch` is false when nothing is internet-reachable (:111-120). A symmetric IPv4 NAT with no IPv6 is declared unpunchable (`reaches`, :145-149).
- Punch (Punch.swift, PunchSockets.swift): both sides bind IPv4 and IPv6 UDP sockets on one port (PunchSockets.swift:103-116), send 21-byte HMAC-authenticated probes every 250 ms to all candidates, 10 s window on phone, 30 s on Mac (Punch.swift:10-14). Confirmed when a probe echoes back. Peers learned from inbound probes are added as targets (Punch.swift:74-80).
- Stream (DirectStream.swift): QUIC (`NWProtocolQUIC`) opened from the same local UDP port so the NAT mapping carries over (:52, :87). ALPN is `faber/<hash(nonce)>`, so only someone who knows the nonce can complete the handshake (:24-26). TLS 1.3 min. The Mac presents ONE embedded PKCS12 certificate shared by every Faber install (passphrase "faber", embedded base64 at :121, loaded :113-119) and the phone accepts any certificate (`done(true)` at :36). So QUIC TLS gives shape only; identity and secrecy come from the inner companion handshake. [V]
- Then the same `CompanionLink` handles it as a normal link; `direct` listener is held for the life of the link (CompanionLink.swift:18-19, :72).
- Phone-side scheduling (DirectUpgrade.swift): attempts only while app is foreground and no better link; backoff 30 s, 120 s, 600 s (:17); resets on network route change (:77-83); blocked permanently for the current network when NAT is symmetric. Moves to Nearby automatically when Bonjour finds the Mac (CompanionClient.swift:175).
- Real-world success: [I] IPv6-global on both sides or cone/consistent IPv4 NAT should work. Carrier-grade/symmetric NAT on both sides will not, and there is no TURN/relay fallback in code. The docs admit this ("Some cellular and office networks (strict NAT) block it", docs/companion-setup.md:92). Only loopback tests exist. [V for no fallback]

## 4. iCloud's role

APIs used [V]: CloudKit private database, one custom zone named "Faber", `CKRecordZone`, change-token based `recordZoneChanges`, `CKDatabaseSubscription` with `shouldSendContentAvailable = true` (silent push), `encryptedValues` for sensitive fields. No `NSUbiquitousKeyValueStore`, no iCloud Drive, no queries (reads zone changes only). Container `iCloud.dev.faber.app` (RelayModels.swift:9; Relay/CloudRelay.swift:18-111; Relay/RelaySupport.swift:54-65).

Records (RelayModels.swift):
- `Mac` (:37): macID, public key (plain), protocolVersion, features (e.g. `punch`), updatedAt; encrypted: name, endpoints.
- `Device` (:82): phone's deviceID, public key, platform, createdAt, `ackedBy` list of Mac ids; encrypted name.
- `Offer` (:116) `offer.<deviceID>`, written by phone: macID, deviceID, createdAt, expiresAt (60 s lifetime, :120); encrypted `punch` = nonce + NAT + candidates.
- `Answer` (:153) `answer.<deviceID>`, written by Mac, same shape.
- `Push` (:189): phone's alert, Live Activity and push-to-start tokens (encrypted), sandbox flag, allowed flag. Lets the Mac learn a changed token while no live link exists.
- Legacy types (Up, Down, Approval, Decision, Alert) are no longer written and the Mac deletes leftovers (:231; CloudRelay.swift:97).

Rendezvous flow [V]:
```
 phone                               iCloud private DB                      Mac
 -----                               -----------------                      ---
 STUN + gather candidates
 save Offer (nonce, candidates) ---> Offer record  --silent push / 30s poll--> sees offer, deletes it (taken once)
 poll every 1s then 3s (PhoneCloud.swift:130-146)                              gather STUN, start punch (30 s)
                                     Answer record <---- save Answer ---------- (CompanionRelay.swift:348-373,
 read Answer, check nonce  <---------                                            CompanionDirect.swift:21-41)
 punch 10 s ----- UDP probes both ways ----- punch
 QUIC connect (same port)  ================ QUIC stream =================>   accept (15 s window)
 inner handshake (X25519 + ChaCha20-Poly1305)
```
- Mac poll interval: 2 s while meeting an offer, 10 s while an ack is waiting, 30 s idle (RelaySupport.swift:50-52). Silent push only hastens a poll: comment states it may be delayed, coalesced or dropped (:48). [V]
- Mac keeps itself out of App Nap while the relay runs, using `beginActivity(.userInitiatedAllowingIdleSystemSleep)` (CompanionRelay.swift:148-156). This still allows idle system sleep. [V]
- iCloud pairing: a phone on the same Apple Account writes a `Device` record; Mac auto-trusts it with `access: .limited` and asks the user to allow terminal/agent control (CompanionRelay.swift:316-343, :335). Phone takes the Mac's key from the `Mac` record (AppStore.swift:577-595). [V]
- Notifications [V]: NOT through CloudKit. Mac sends APNs HTTP/2 directly, JWT-signed with the user's `.p8` (LiveActivityPusher.swift:7, :118; LiveActivityPush.swift:150-212: push types `alert`, `liveactivity`, `background`, priority 10, expiration by kind). Alerts for `permission` and `input` live 24 h, outcomes 4 h (LiveActivityPush.swift:25-33). Retract is a silent `background` push that removes delivered banners when the user answers on the Mac (LiveActivityPusher.swift:326-331; Mobile/Push/Push.swift:41-49). Notification Service Extension adds the agent logo (Notify/NotificationService.swift). Phone sends tokens to the Mac over the live link (`Command.registerPush`, Wire.swift:303) and also via the iCloud `Push` record.
- Data leaving the Mac is documented at docs/companion-setup.md:99-105. APNs payload includes alert text in clear to Apple. [V]

## 5. Pairing and auth

Key material [V]:
- Mac identity: long-term Curve25519 key in macOS Keychain (`KeychainSecretStore(service: "dev.faber.companion")`, CompanionServer.swift:64, :205-210). Secret store uses `kSecAttrAccessibleWhenUnlocked` (FaberCore/SecretStore.swift:32).
- Phone identity: Curve25519 key and device UUID in iOS Keychain, `AfterFirstUnlockThisDeviceOnly` so notification actions work after reboot (Mobile/Connection/Vault.swift:18-52). Pinned Mac public key stored with the pairing (Vault.swift:5-16).

Pairing modes [V]:
1. QR/link `faber://pair/<base64url>` carrying version, macID, Mac public key, 32-byte one-time secret, 4-byte expiry, and IPv4 endpoint records (Pairing.swift:171-231). Offer lifetime 5 min, 5 failed attempts, single use (Pairing.swift:173-189; CompanionLink.swift:135, :146).
2. iCloud same-account (section 4), limited access until the Mac user allows.

Handshake (Crypto.swift:60-153) [V]:
- paired: secret = ee | es | se | ss (X25519 x4, fresh ephemerals each side). pairing: ee | es | PSK. HKDF-SHA256 with salt from both nonces and info = transcript hash over version, mode, device id, Mac key, device key, name, ephemerals and nonces. Outputs two directional ChaCha20-Poly1305 keys and a session id (:84-90).
- Nothing is trusted until the first sealed message opens (CompanionLink.swift:143-152); only then does a new phone join the book (`completePairing`, CompanionServer.swift:330).
- Mutual authentication and forward secrecy: yes in paired mode. In pairing mode the phone's static key is not in the secret; it is proven only by PSK, then registered (TOFU bound to the QR).

Replay and integrity [V]:
- Per-direction counter used as the 12-byte nonce, receiver accepts only exactly next counter, session id is AEAD associated data, so replay, drop or reorder tears the link (Crypto.swift:155-190). Tests cover flipped bit, replay, reorder, cross-session frame (ChannelTests.swift:95-135).
- Cross-session replay is blocked because both nonces feed the key derivation. Command-level staleness: approvals carry UUIDs, stale answers are refused (`ErrorCode.staleApproval`, Wire.swift:125-127, :340).

Access model [V]: `DeviceAccess` full or limited (Access.swift:4). Every `Command` case maps to a `Need` (none, control, controlUnlessChat) via an exhaustive switch so new commands cannot silently gain shell access (Access.swift:17-29). Mac enforces on every command (`refusal`, CompanionServer.swift:305-312; CompanionLink.swift:164).

Revocation [V]: removing a phone closes its links, drops its book entry, deletes its CloudKit records, and keeps revoked ids and keys so the phone cannot re-enroll through iCloud without a code (CompanionRelay.swift:181-190, :317-320).

Security gaps and notes:
1. [V] QUIC TLS is unauthenticated by design (shared embedded cert, verify block accepts anything, DirectStream.swift:36, :113-121). The private key ships in every binary. Safe only because the inner handshake and the nonce-bound ALPN carry the security. Anyone who obtains the nonce (it rides in an encrypted CloudKit field) could open a QUIC stream, but still cannot pass the inner handshake.
2. [V] Plain TCP on LAN: any LAN host can connect and speak the handshake; protection is entirely the inner handshake. Handshake is bounded to 4 KB and 8 unauthenticated slots. Reasonable.
3. [V] iCloud trust model: anyone who can write to the user's private CloudKit zone (iCloud account compromise) can enroll a phone key; mitigated by `limited` access and an explicit Mac prompt. Limited phones can still send Forge chat messages (`sendChat` need is `.none`, Access.swift:24-26) which an agent will act on, though permission answers need control. [V]
4. [I] The Mac public key in the iCloud `Mac` record is not signed; first-time iCloud pairing trusts the account. Later link verifies the pinned key and `macKeyChanged` stops the link (AppStore.swift:677-679). A forged `Mac` record at first pairing is the exposure.
5. [V] Probes can be replayed as sent (comment at Punch.swift:27); low impact since they only prove nonce knowledge.
6. [V] APNs alert text reaches Apple in clear; documented.
7. [V] Counter nonce 4 zero bytes + 64-bit counter, plus per-session keys; no nonce reuse across sessions. Fine.
8. [I] `Data.random` uses `UInt8.random` (system CSPRNG), acceptable.

## 6. Protocol

All in Wire.swift (393 lines). `protocolVersion = 2`, hello with other version is refused (:4; CompanionLink.swift:145; unsupportedVersion reject).

Client to Mac, `ClientMessage`: hello, request(id UInt32, Command), ping, pong (:351-356).
Mac to client, `ServerMessage`: helloAck, snapshot, screen, chat, sizing, ack(id), reply(request, Reply), notice, failure, ping, pong (:358-373).

`Command` has about 45 cases (:216-304): approvals (`answer`, `answerPermission`, `answerQuestion`, `rejectAndTell`), typing (`reply`, `sendText`, `sendKey`, `sendCtrl`, `paste`), `stop`, terminal watching (`subscribeScreen`, `resizeScreen`), chat (`subscribeChat`, `sendChat` with `steer` or `queue` delivery, `attach` chunks, `retry`, `resend`, `turnAction`, `earlier` paging, `searchChat`, `fetch` blob by offset), session creation (`newChat`, `newTerminal`, `newAgent`, `resumeThread`, `listThreads`), `setPreventSleep`, `registerPush`.

Streaming [V]:
- Snapshot: whole state (workspaces, tabs with state, approvals, inbox, capabilities), sent to everyone on any change, monotonically increasing `revision`; client drops stale (CompanionServer.swift:405-413; CompanionClient.swift:331-336 handling). If the link is backed up (>8 pending writes) the snapshot is skipped and resent on the next 5 s beat (CompanionLink.swift:77-86, :244-246).
- Screen: Mac polls the terminal at 10 Hz per watched tab, `ScreenDiffer` hashes rows, sends diff or whole frame (whole if over half changed), `seq`/`baseSeq` chain; phone resubscribes for a whole frame if the chain breaks (Screen.swift:116-171; CompanionLink.swift:205-228). Max 4 watched tabs per link. Backpressure: skips tick when `pending > backlog/2`.
- Chat: same pattern with `ChatDiffer` (Chat.swift:430; CompanionLink.swift:224-228). Rows keep stable ids while text grows. This is the streaming-reply mechanism. It is poll-and-diff of the whole thread view at 100 ms, not token-by-token events. [V]
- Request/response: client `exchange` assigns UInt32 id, 10 s default timeout, continuation resumed on ack/reply/failure (CompanionClient.swift:121-140).

Reconnect [V]: client loop tries every target in order (Bonjour, manual, stored endpoints), exponential backoff 1 s to 30 s with jitter (Phone.swift:20-35), restarts on path change, verifies link after route change with a 3 s ping probe (CompanionClient.swift:210-220), keepalive ping every 15 s, drops at 40 s of silence (:351-363); Mac drops at 45 s. Reconnect resets `lastRevision` so the next snapshot is whole.

Ordering [V]: inherited from one TCP/QUIC stream plus strict counter, so in-order and exactly-once per session. No cross-session sequence.

Sync [V]: state is Mac-authoritative snapshots; no merge. Phone caches chat state locally (`ChatCache`, AppStore.swift:900).

Offline queue [V, absent]: no outbox. `exchange` throws `.offline` when no session (CompanionClient.swift:124); `answer` throws `.needsDirect` (AppStore.swift:258-264). Commands are not queued for later delivery. Messages the Mac queues for a running turn (`queue` delivery) are an agent feature, not a link feature.

## 7. iOS background behavior, Mac sleep

iOS [V]:
- `UIBackgroundModes` is only `remote-notification` (Mobile/Info.plist:64-67). No fetch, processing, VoIP, or audio mode.
- On backgrounding the app saves chats and closes the link, stops Bonjour and polling (AppStore.swift:660-667). So the live link does not survive suspension. There is no background socket.
- While closed, the user hears via APNs alerts (Mac-sent) and Live Activity updates (Mac-sent push, `liveactivity` push type, with push-to-start token so the Mac can start one while the app is closed) (LiveActivityPush.swift:150-165).
- Silent push (`content-available`) from CloudKit subscription or Mac `background` retract wakes the app briefly: `didReceiveRemoteNotification` syncs iCloud or retracts banners (Mobile/Push/Push.swift:41-49). Best-effort by Apple's rules. [V for code, I for reliability]
- Approvals while closed: Live Activity buttons Allow and Deny run `LiveActivityIntent`s in the app process with `requiresLocalDeviceAuthentication` on Allow (Shared/ApprovalIntents.swift:6-39). `decide` opens a link on demand: Bonjour/TCP first, else one bounded iCloud rendezvous and punch, whole thing capped at 25 s (AppStore.swift:268-300, :76). Tapping a banner opens the app (`openFromNotification`, Push.swift:56-59). No `UNNotificationAction` buttons were found (grep, Mobile/Shared). [V]

Mac sleep [V/I]:
- Relay holds App Nap off but allows idle system sleep (CompanionRelay.swift:151). Faber has a separate FaberInsomnia package that keeps the Mac awake while agents work, with a helper for lid-closed mode, controllable from the phone (`setPreventSleep`, Wire.swift:298-299; Packages/FaberInsomnia).
- When the Mac sleeps: listener and relay stop responding; wake triggers re-listen and an immediate iCloud sync (CompanionServer.swift:120, CompanionRelay.swift:98). Direct attempts back off 30/120/600 s (DirectUpgrade.swift:17), described in code as "A Mac that sleeps ... is not worth a write to iCloud every few seconds". No Wake-on-LAN or wake-from-phone code found (grep). [V]
- Alerts for agent events while the Mac sleeps cannot be sent because the Mac is the APNs sender. [I, follows from design]

## 8. Entitlements and capabilities

Mac (Scripts/Faber.entitlements, Scripts/Faber-Cloud.entitlements):
- Base: `cs.disable-library-validation`, audio-input, camera, location. No app sandbox. [V]
- Cloud build adds iCloud container `iCloud.dev.faber.app`, CloudKit service, `icloud-container-environment` ($(FABER_CLOUD_ENV)), `aps-environment` (Faber-Cloud.entitlements:5-16). Release script embeds a Developer ID provisioning profile and signs with only the keys the profile grants, `aps-environment` forced `production` (README.md:60; Scripts/release.sh:112-116). [V]
- Code reads its own entitlements before touching CloudKit, because CloudKit raises an Objective-C exception otherwise (CompanionRelay.swift:73-83). [V]
- Info.plist: `NSLocalNetworkUsageDescription`, `NSBonjourServices _faber._tcp` (App/Info.plist:108-117), `LSMinimumSystemVersion 27.0`.

iPhone (Scripts/FaberMobile-Cloud.entitlements):
- iCloud container, CloudKit, `icloud-container-environment`, `aps-environment`, `com.apple.developer.usernotifications.communication` (Communication Notifications for avatar). Live Activities via `NSSupportsLiveActivities` (Mobile/Info.plist:48). Info.plist keys: Local Network, Bonjour, camera (QR scan), URL scheme `faber`, `remote-notification` background mode. [V]
- Extensions: FaberNotify and FaberWidgets, no App Group needed (docs/companion-setup.md:25).

Portal setup the docs require (docs/companion-setup.md:11-44): 5 explicit App IDs, iCloud container, Push, Communication Notifications, CloudKit schema deploy to Production for `Mac`, `Device`, `Offer`, `Answer`, `Push` (no indexes needed), APNs .p8 key. [V]

## 9. Completeness, tests, known issues

- Works (by code and tests): crypto handshake, framing, counters, device book, access gating, QR payload, iCloud relay models and failure classification, STUN parse (RFC 5769 vectors), candidate selection, punch state machine, QUIC loopback, APNs request building, retract logic, Live Activity push planning. [V]
- Test counts, FaberCompanion package: roughly 290 test functions/cases across 15 files (counts by grep of `@Test|func test`; e.g. DirectTests 48, ModelTests 46, LiveActivityPushTests 41). FaberDaemon and FaberControl have their own larger suites. Tests were not run. [V for existence, N for pass/fail]
- Not tested in repo: real-network hole punching, CloudKit round trip against live iCloud, iOS background behavior. [V by inspection]
- Stubs/TODO: grep for TODO/FIXME/HACK across App/Companion, Mobile, FaberCompanion/Sources, Shared, Notify returned nothing. No stubs found. [V]
- Known limitations stated in code or docs: strict NATs block direct; no relay fallback; APNs key must be supplied by owner or phone gets nothing while closed; remote (ssh) worktrees not searchable (unrelated). [V]
- Smell: `Mobile/Connection` and `AppStore.swift` is 1008 lines, a single large store. `CompanionServer` exposes many injected closures (`execute`, `ask`, `readScreen`, `readChat`, ...) instead of a protocol. Not a bug. [I]
- Working tree is dirty (7 UI files modified, git status) but none are in link code. [V]
- Faber-ade is an older worktree snapshot; do not port from it. [V]

## 10. Port assessment for Rick

Rick context from the task: native Swift macOS 27 agent, no iOS app, wants task send, streaming replies, phone approvals, maybe live screen, alerts when app closed, personal use, Developer ID signing.

Reusable almost as-is (package-level copy; Swift 6.2, macOS/iOS 27, no deps):

| Need | Faber files | Reuse | Change needed |
| --- | --- | --- | --- |
| E2E handshake, replay-safe channel | FaberCompanion/Crypto.swift, Frame.swift | verbatim | rename labels (`faber-companion/v1/...`) optional |
| Device book, access levels, QR payload | Pairing.swift, Access.swift | high | replace `Command.need` mapping with Rick's commands |
| Mac server (listener, Bonjour, limits, heartbeat) | App/Companion/CompanionServer.swift, CompanionLink.swift | high | strip terminal sizing, screen watch, chat specifics; keep accept/auth/dispatch/backpressure |
| Phone client (Link, Session, reconnect, Backoff, path monitor) | Mobile/Connection/Link.swift, CompanionClient.swift, Phone.swift | high | new iOS app target is required |
| Rendezvous, relay | Relay/*, CompanionRelay.swift, PhoneCloud.swift | high | new container id, new App IDs, schema deploy |
| Direct (STUN, punch, QUIC) | Direct/* | verbatim | consider swapping the shared embedded cert for a per-Mac self-signed one pinned via the iCloud/QR key (hardening) |
| APNs alerts, Live Activity, retract | LiveActivityPush.swift, App/Companion/LiveActivityPusher.swift, Notify/, Shared/ | high | Rick's alert kinds and payload; keep JWT/HTTP2 code |
| Approvals from lock screen | Shared/ApprovalIntents.swift, AppStore.decide/withLink | medium | wire to Rick's approval model |

Rick's needs vs Faber:
- Task sending: map to a new `Command.sendTask(text, options)`; Faber's `reply`/`sendChat`/`newAgent` are the pattern. Effort S once the transport exists.
- Streaming replies: Faber streams by polling `readChat` at 100 ms and diffing rows with stable ids (CompanionLink.swift:205-228, Chat.swift:430). Works, simple, and fine for text. For Rick, a push-style `ServerMessage.delta(taskID, seq, text)` event stream is cheaper and more natural if Rick already emits tokens; the diff approach is a good fallback. Effort S to M.
- Approvals from phone: Faber has `Approval` (UUID, expiry, tool, detail), stale-answer refusal, `answer` command, alert plus retract, Live Activity buttons (Wire.swift:125, 217; ApprovalIntents.swift). Direct fit. Effort S to M.
- Alerts while app closed: fully covered by direct-APNs design, needs owner's .p8 and the phone's token registration (Wire.swift:303). Effort S (config) to M (UX).
- Live screen view: NOT covered. Faber's `ScreenFrame` is text cells. Rick would need ScreenCaptureKit capture, encode (HEVC/H.264 via VideoToolbox or JPEG tiles), a new binary frame type (current frames cap 4 MB and are JSON, Frame.swift:7, Wire.swift:375), flow control over QUIC (a separate unreliable/datagram or a second stream would be better than the single ordered stream with head-of-line blocking), and a Mac Screen Recording permission (Rick presumably has this already). Effort L. Direct path should carry it; iCloud path cannot.
- Offline queue: absent in Faber. Rick would need an outbox on the phone (or accept "must be connected"). Effort S to M. Approvals from a notification need the link on demand, as `withLink` does.
- Mac asleep: same limitation as Faber. Decide on Rick's sleep policy (caffeinate while a task runs) before promising phone reachability. Faber's FaberInsomnia package is a reference but is a privileged helper; skip for personal use unless lid-closed mode matters.

Fit for personal use with Developer ID:
- Yes for the Mac side. Faber ships Developer ID with a provisioning profile that carries iCloud and push entitlements (README.md:60; docs/companion-setup.md:127-130). Developer ID plus CloudKit and `aps-environment` requires an explicit App ID with those capabilities and an embedded Developer ID provisioning profile; otherwise the app is killed at launch (README.md:60). [V]
- The iPhone app needs a paid Developer account and a device-signed or TestFlight build (7-day limit applies only to free accounts; paid dev builds last a year). [I]
- Local-only fallback with no iCloud and no APNs: LAN (Bonjour/TCP) plus manual/Tailscale address works with zero Apple services. Faber supports it ("Without FABER_CLOUD=1 everything builds and runs, and iCloud stays off", docs/companion-setup.md:50). [V]
- Alerts without APNs are impossible when the app is closed. Local notifications cannot fire if the phone app is not running.

Effort summary:
```
 Slice                                              Effort
 -------------------------------------------------  ------
 Copy FaberCompanion crypto/frame/pairing/direct     S
 Mac server + link, trimmed to Rick's commands       M
 New iOS app (pairing UI, task list, chat, approvals) L
 iCloud relay + container + schema + entitlements    M
 APNs alerts + notification extension + Live Activity M
 Streaming reply protocol                            S-M
 Live screen over QUIC (capture, encode, UI)         L
 Offline outbox                                      S-M
 Total for everything                                L
 Total for "LAN + iCloud pairing + approvals + alerts, no screen"  M-L
```

Suggested order for Rick: (1) copy crypto/frame/pairing and a trimmed server, LAN only; (2) iOS app with tasks and approvals; (3) iCloud rendezvous and direct QUIC; (4) APNs alerts; (5) live screen as a separate stream.

## Areas not covered

- Did not read: Mobile/Views (UI), Mobile/Store/AppStore.swift beyond lines 250-300 and 620-700, App/Companion/AppModel+Companion*.swift (command-to-Mac mapping), CompanionPane.swift, LiveActivity.swift, Board.swift, ChatExtras/ChatCompose bodies, FaberCompanion Sizing, ScreenGrid.
- Did not run or build anything, did not run tests, so pass/fail of the ~290 tests is unknown.
- Did not diff Faber against Faber-ade beyond noting it is a git worktree and older.
- Did not check the FaberDaemon/FaberControl wire (separate local IPC, not the phone link).
- Did not test real-world direct connectivity or CloudKit latency.
- Did not verify the embedded PKCS12 certificate's validity dates or that the Production CloudKit schema is deployed.
- Docs were used only to cross-check; each cited behavior above was also located in code except the portal setup steps (docs/companion-setup.md:11-44), which are process steps, not code.
