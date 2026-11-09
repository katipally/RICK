# Sandbox

Design spec for P3. Written 2026-11-06 for macOS 27.

Delegated tasks run on one of two targets. Quick work that needs your own logins runs on your Mac. Long, risky or parallel work runs in a throwaway macOS VM that Rick clones from a golden image, drives, and deletes. Nothing the VM does can reach your accounts or files.

```
                        task(op: start, brief, target: auto | mac | sandbox)
                                         |
                                  SandboxRouter.decide
                                         |
                  +----------------------+----------------------+
                  | mac                                         | sandbox
                  v                                             v
      Rick's tools on your Mac                       SandboxManager.acquire
      (your logins, files, screen)                              |
                                          clone golden -> boot headless -> guest daemon
                                                                |
                                          model drives the VM through its MCP server
                                          + `sandbox exec` for shell commands
                                                                |
                                                  release: stop, delete (or keep)
```

## Pieces

```
 Rick app                              lume serve (:7777)            Task VM (macOS guest)
 +----------------------+   HTTP      +------------------+   VZ     +-----------------------+
 | SandboxManager       |------------>| clone / run /    |--------->| cua-spacesd :3211     |
 |  LumeClient          |             | stop / delete    |          |  /health  /mcp        |
 |  LoopbackRelay ------+--------------------------------------TCP->|  cua-driver tools     |
 +----------+-----------+  127.0.0.1:N -> VM ip:3211               +-----------------------+
            |
            | MCPRegistry.attach(vm.mcpServer)
            v
   find_mcp_tools / call_mcp_tool / mcp_* tools
```

- **lume** (MIT) is the VM runtime. Rick talks to its HTTP API (`libs/lume/src/Server/Server.swift`). Rick does not bundle it. Settings can let Rick start `lume serve` as a child in its own process group when none answers.
- **cua-spacesd** (in the guest, port 3211) serves `/health` and a Streamable HTTP `/mcp` over the cua-driver tool registry (MIT cua-driver, `libs/cua-driver/contract/manifest.json`): `click`, `type_text`, `press_key`, `hotkey`, `scroll`, `get_window_state`, `get_desktop_state`, `list_apps`, and more. Rick does not bundle it either; the golden image carries it. The AGPL parts of cua (som, OmniParser) are not used.
- **LoopbackRelay** is a TCP relay from Rick's loopback to the VM's port 3211. `MCPConnection` accepts plain HTTP only on loopback, and relaxing that rule for every server is the wrong fix.

## Golden image

One golden VM per image reference, named `rick-golden-<12 hex of sha256(image)>`. It is pulled once with `POST /lume/pull/start`, never booted, and never edited. Default image: `ghcr.io/trycua/macos:26` (the full tier: autologin user `lume`, SIP off, ssh, cua-spacesd at login with its Screen Recording and Accessibility grants, Chrome, Homebrew; `libs/images/macos/image.json`). The `-slim` and `-xcode` tags of that repository work too. A plain `macos-tahoe-vanilla` image has no cua-spacesd and fails the readiness check with a message that names the image.

```
 no golden --> disk check (>= 30 GB free) --> pull/start --> poll every 3 s
                                                    |            |
                                          percent moves     no move for 10 min
                                                    |            |
                                                  ready       "stalled" error
```

The download has no fixed deadline, because its length depends on the network. `SandboxManager.prepare()` starts it without waiting, and `status` reports the percent. Concurrent tasks share one download. Cancelling the last waiter on Stop Everything leaves the pull running in lume, and the next call joins it.

## Task VM lifecycle

```
 acquire(owner)
   |  1. lume up?  no -> start `lume serve` (only if sandbox_enabled), wait <= 15 s
   |  2. take a slot (sandbox_max_vms, never above 2), queue FIFO when full
   |  3. write vms/<name>/setup/env-token (0700 dir, 0600 file) + owner.pid
   |  4. POST /lume/vms/clone   golden -> rick-vm-<8 hex>     (APFS clonefile, own MAC and machine id)
   |  5. POST /lume/vms/<name>/run  noDisplay, vnc disabled, setup share read-only (+ shared folder)
   |  6. poll GET /lume/vms/<name> for an address        backoff 0.5 s doubling to 4 s, <= 180 s
   |  7. start the relay, poll GET /health               backoff 1 s doubling to 5 s, <= 180 s
   |  8. one authenticated get_screen_size               proves token and driver
   |  9. poll GET /lume/vms/<name> for sshAvailable      1 s steps, <= 30 s, soft: only `sandbox exec` needs it
   | 10. MCPRegistry.attach(server named <name>)
   v
 SandboxVM  --- task runs ---  release(vm, keep:)
                                   stop, then delete (or rename to rick-kept-*), detach, free slot
```

Any failure after step 3 stops and deletes the half-built clone and frees the slot. A task sent to a VM never falls back to your Mac when the VM fails: it ends `failed` with the reason, because a risky task silently moving to your real machine defeats the point.

Slots: lume refuses a third macOS guest (409), and Apple's license allows two. Rick queues before that happens. Lume's own count includes VMs you started yourself; a 409 surfaces as "no macOS VM slot is free".

`reapOrphans()` runs at launch. It deletes `rick-vm-*` VMs whose `vms/<name>/owner.pid` names no live process, so a crash cannot leave clones piling up, and a second Rick process (CLI engine beside the app) never reaps the other's VMs. Kept VMs (`rick-kept-*`) are never reaped.

## Guest control path

Chosen: **cua-spacesd `/mcp` over HTTP, bearer token, through the loopback relay.** Registered as an MCP server (`MCPServerConfig`, http, protocol `2025-06-18`), so the existing `find_mcp_tools`, `call_mcp_tool` and `mcp_<server>_<tool>` plumbing drives the VM with no new tool path. The `sandbox` tool adds what MCP lacks: `exec` and `screenshot`.

Why not `lume ssh` running `cua-driver mcp` over stdio:

1. The macOS image ships cua-spacesd, not a standalone `cua-driver` (`libs/images/macos/files/install-guest.sh` installs `Cua Spacesd.app`). The driver is linked into the daemon.
2. Screen capture and Accessibility need the Aqua login session and the app bundle's TCC grants. A process started over ssh has neither. The daemon runs as a LaunchAgent in the GUI session (`com.trycua.spacesd.plist`), which is why it works.
3. lume's ssh is a password login to user `lume` (`libs/lume/src/Commands/SSH.swift`). It is fine for shell commands, which is exactly where Rick uses it (`sandbox exec`), but it is the wrong channel for GUI control.

Token: Rick makes 32 random bytes per VM and shares a read-only folder named `setup` containing `env-token`. The guest mounts it at `/Volumes/My Shared Files/setup`, and the image's launcher (`start-spacesd.sh`) installs it as the daemon's token before it serves. This is the same flow cua's own SDK uses (`cua-vmm` `macos_setup_share`). No token is baked into the image. A guest reachable on `0.0.0.0:3211` answers only a request with the bearer token (`/health` is the one unauthenticated route).

Why a custom client for screenshots: `MCPConnection` caps a reply at 1 MB, and a desktop PNG passes that. `sandbox screenshot` calls `get_desktop_state` itself (long edge 1280) and saves the PNG beside the VM's files. The model drives the VM with `get_window_state` text trees through the normal MCP path.

## Routing policy

`SandboxRouter.decide(goal:hints:)` is pure and deterministic, so a restarted task lands where it started. It returns a target and the reasons.

```
 requested mac / sandbox ---------------------------------------> that (user wins)
 sandbox off or lume missing -----------------------------------> mac
 needs your accounts, files, apps, screen, "log in to" ---------> mac   (a VM has none of them)
 long-running | installs / runs unknown code | untrusted
   download | runs beside other work | another task uses the screen -> sandbox
 otherwise (quick, low risk) -----------------------------------> mac
```

The routing line is written to the task's journal as a notice (`Runs in a sandbox VM: ...` or `Runs on this Mac: ...`). A resumed task reads it back and returns to the same target; if the sandbox is gone it refuses to resume rather than move to your Mac.

## Failure modes

| What breaks | What Rick does |
|---|---|
| lume not installed | `lume is not installed...` error; `auto` routes to the Mac, `sandbox` is refused |
| lume installed, server down | starts `lume serve` (sandbox enabled), else the unreachable error |
| `sandbox_lume_url` not loopback http | rejected: lume has no auth and VM addresses are local |
| Low disk (< 30 GB free) | `lowDisk` before the pull starts |
| Pull stalls or network drops | stall error after 10 min without progress; call again to resume joining lume's pull |
| No address, no daemon within 180 s | the half-built clone is deleted; error names the image |
| Wrong token or driver not ready | caught by the authenticated probe, not mid-task |
| ssh not up after the daemon is | `sshAvailable` (lume's own probe of port 22, which `lume ssh` requires) is awaited up to 30 s; if it never turns true the VM is still handed out with a notice that `sandbox exec` will fail |
| Third VM requested | queued; "Waiting for a free sandbox slot" notice |
| Stop Everything | queued and booting acquisitions end, VMs are force-stopped and deleted (<= 20 s) |
| Quit | VMs force-stopped, 3 s bound; a lume Rick started is killed (its VMs die with it); leftovers are reaped next launch |
| Rick crash | reaped next launch by `owner.pid` |

## Settings

Keys in `settings.json`.

| Key | Default | Meaning |
|---|---|---|
| `sandbox_enabled` | `false` | Delegated tasks may use VMs. Also consent to start `lume serve`. |
| `sandbox_image` | `ghcr.io/trycua/macos:26` | Golden image. `name:tag` or `registry/org/name:tag`. |
| `sandbox_max_vms` | `2` | Clamped to 1...2. |
| `sandbox_keep_vms` | `false` | Keep a finished task's VM (stopped, renamed `rick-kept-*`) instead of deleting it. |
| `sandbox_lume_url` | `http://localhost:7777` | Loopback only. |
| `sandbox_shared_folder` | none | One host folder mounted read-only at `/Volumes/My Shared Files/<name>`. |

## Security

- A VM sees no host file unless `sandbox_shared_folder` is set, and then only that folder, read-only. The token folder is also read-only and holds only that VM's token.
- Credentials never go in. The VM has no keychain, no browser profile and no Rick settings. The guest has outbound network (NAT), so a shared folder's contents could be sent out by a task that reads them; share nothing sensitive.
- The token is per VM, 32 random bytes, kept in memory and in the owner-only folder until the VM is retired. It sits in the attached MCP server's headers: that server is never written to `mcp.json`.
- A sandboxed task's Mac-side tools are withheld (`SandboxRouter.hostTools`: shell, files, computer, browse, mail, and the rest). Only the VM's MCP server, `sandbox`, the web tool and Rick's own state tools remain.
- `sandbox exec` and `sandbox start` ask like other changes; "Always allow" applies per action.
- Text read inside the VM is untrusted data, the same as any tool result.

## Wiring

Built here: `RSandbox` module, `sandbox` tool, `task start target`, engine routing and lease, Stop Everything and quit hooks on `Engine`. The app still has to create the manager, pass it to `ToolSystem` and `EngineHost`, give a sandboxed task its tools, and add the Settings rows. The list is in the P3 hand-off report.
