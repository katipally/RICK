# Can Rick use the user's real Safari as its browser? (research, 2026-11-01)

Scope: read-only research. Nothing under Desktop was edited. Safari was never launched or driven, no AppleScript was sent to it, no Safari setting or default was read or changed, no Develop feature was enabled.
Local commands run: `sw_vers`, `safaridriver --version`, `safaridriver --help`, `man safaridriver`, `defaults read <Safari.app>/Contents/Info` (version only), `sdef` on Safari.app. One slip to disclose: I ran `ls ~/Library/Safari` once, which listed file names only. I read no history, cookies or bookmarks.
Labels: **[V]** verified (Apple primary doc or local file or command output), **[S]** secondary (third party, self-reported, or aggregator), **[U]** unverified (not found, or conflicting). Every URL was fetched 2026-11-01.

```
             WHAT THE OWNER BELIEVES
   "Apple gives enough freedom to use real Safari"

   TRUE                                   FALSE / NOT YET
   ---------------------------------      -----------------------------------
   Developer ID + notarized Safari        No API to turn on the dev switches
   extension is allowed (Safari 18.4+)    (user must tick them, admin password
   Apple Events can run JS in any tab     for safaridriver --enable)
   Safari 27 ships its own MCP server     Apple's own agent lane is an ISOLATED
   Rick is unsandboxed, already has       window with NO sign-ins
   the Apple Events entitlement           No trusted-input API, no CDP twin
                                          Extension needs user-granted
                                          per-site access, cannot self-enable
```

---

## 0. Bottom line

1. **Safari is NOT good enough as Rick's primary browser today if "primary" means: signed-in, background, typed input, works like Chrome via CDP.** Apple's blessed agent route (Safari 27 `safaridriver --mcp`) is deliberately isolated from the user's sign-ins. The route that does reach signed-in pages and runs in the background (Safari Web Extension) is allowed outside the App Store, but nobody I found ships it as a Developer ID agent product, and it carries real user-setup friction.
2. **Safari IS good enough as a strong second lane**, and for a macOS-27-only app it is the only browser guaranteed to exist on every machine.
3. **Recommended combination (details in section 5):**
   - Lane 1, cheap and ships first: **Safari MCP (`safaridriver --mcp`) as an isolated "clean browser" lane**, wrapped as a few Rick tools. No sign-ins. Effort S.
   - Lane 2, the real prize: **Rick-owned Safari Web Extension + native bridge** for signed-in pages. Effort L. Decide after test T4.
   - Lane 3: **AX/Cua** for browser chrome, prompts, file pickers, passkey sheets, and as the fallback when neither lane applies. Already in Rick.
   - Lane 4 (optional): **Rick-owned `WebPage`/WKWebView** with its own persistent store when the user signs in once inside Rick. Effort M.
   - Apple Events `do JavaScript` is a stopgap and a diagnostic aid, not the product. Effort S.
4. **Chrome via CDP through Cua stays the best-supported route for signed-in work** (exact binding, refs, typing, upload, documented background posture). Users whose default browser is Chrome/Edge/Brave should keep using it. Safari is not a replacement, it is the second engine.

---

## 1. What Rick's browser worker needs today (from code)

Source: `/Users/yashwanthreddy/Desktop/Project-RICK/RICK/Packages/RickKit/Sources/RChat/BrowserTool.swift`, `BrowserVerification.swift`, `ComputerTurn.swift:99-102`, `EmbeddedCUADriver.swift:103` [V, local, 2026-11-01].

Registered only inside delegated workers (not in the parent chat). Two tools, four CUA driver calls underneath.

| Rick tool op | What it does | CUA driver call |
|---|---|---|
| `browser open` | start an isolated temp profile, background | `browser_prepare` (profile `isolated_new`) |
| `browser bind` | bind a real browser window to an exact target and tab ids, must be `binding_quality: exact` | `get_browser_state` (pid + window_id) |
| `browser inspect` | fresh DOM snapshot `semantic_v2`: `refs` (actionable), `content_refs`, outline, `query`, continuation, `snapshot.id`, `complete` flag, page url/title, per ref `visibility`, `states.protected`, `states.checked` | `get_browser_state` |
| `browser click` | click a ref from the latest snapshot, `delivery_mode: background`, `input_route: dom_event` (untrusted DOM event), per-click approval, destructive-label check | `browser_click` |
| `browser navigate` | http(s) URL only, no credentials in URL, 2000 chars | `browser_navigate` |
| `verify_browser` | read-only check of url, title, element name, checkbox state on a complete snapshot, never reads password-like names | `get_browser_state` |

Safety scaffolding Rick already has and any Safari lane must reproduce: ref invalidated by any navigation or newer snapshot, pid re-check against restarts, approval per click, budget (calls and minutes), Stop cancels and ends session, page text treated as untrusted, only one op at a time.

Not supported today (gaps the Safari work would also need to fill): typing into DOM fields (Rick uses `computer`/`type_text` instead), select, scroll, upload, downloads, dialogs, tab list/switch/create/close, wait for load or network idle, screenshot of a tab, attach to the user's profile, JS.

---

## 2. Safari-specific notes already in Ref

All [V, local, 2026-11-01]. Paths under `/Users/yashwanthreddy/Desktop/Project-RICK/Ref/`.

- `cua-main/libs/cua-driver/docs/browser-engine-support-plan.md` lines 43-60: Safari automation = `safaridriver` + WebDriver; Cua "must not present a new WebDriver automation window as attachment to the person's existing Safari profile"; existing-profile attachment stays a structured refusal.
- `.../browser-tool-implementation-plan.md` line 591: "Safari Apple Events may expose active-window or mutable tab-index semantics; v1 must not mint a durable exact tab ID from a heuristic ordinal." Line 602: Safari typed mutation deferred.
- `cua-main/docs/content/docs/cua-driver/guides/browsers.mdx` line 11: Safari, Firefox, WKWebView return `browser_route_unavailable`.
- `.../rust/Skills/cua-driver/BROWSER.md` lines 508, 533: Safari = "native window state only", typed page mutation unsupported.
- `.../crates/platform-macos/src/browser/browser_js.rs`: a legacy Apple Events bridge exists for Safari (`tell application "Safari" ... do JavaScript ... in matchedDoc`), matching the window by title substring, falling back to `document 1`. The auto-enable helper only patches Chromium Preferences JSON and bails for Safari (`No profiles directory`). So **Cua never turns on Safari's JavaScript-from-Apple-Events switch**. Error text tells the user to enable it.
- `.../Skills/cua-driver/MACOS.md` line 62: Cmd-L in Chrome/Safari/Arc steals focus even when pid-targeted.
- `.../crates/platform-macos/src/focus_guard.rs` lines 9-12: Safari/WebKit "will sometimes pull itself to the front" on an `AXSelectedText` write into a focused input.
- `.../crates/platform-macos/src/ax/tree.rs` lines 163-166: a backgrounded Safari returns an empty `AXChildren` tree; the driver unions in `AXWindows` to get windows.
- `Peekaboo-main/CHANGELOG.md` 4.8.0 (2026-10-03): "Recognize Safari's framework-linked executable and scroll-area containers for eligible exact-window background wheel dispatch"; `WindowRoutedApplicationClassifier.swift` special-cases Safari.
- `cua-main/libs/cua-driver/docs/browser-existing-profile-attachment-plan.md` lines 66-80: for Chrome, the signed-in profile route is `chrome://inspect/#remote-debugging`, and Chrome may show an "Allow remote debugging?" prompt for every new WebSocket connection. Useful as the honest Chrome comparison.

Rick's own repo: `RICK/project.yml:50,66` shows the `com.apple.security.automation.apple-events` entitlement and `NSAppleEventsUsageDescription` = "Rick controls Mail and Messages..." (must be reworded for Safari). Rick is not sandboxed, hardened runtime on [V].

---

## 3. Route by route

### 3.1 Route A: AppleScript / Apple Events

```
 Rick (Developer ID, hardened, apple-events entitlement)
   |  NSAppleScript / osascript / SBApplication
   v   TCC "Automation: Rick wants to control Safari"  (one prompt per target app)
 Safari  --(do JavaScript, needs user-ticked switch)--> page MAIN world of that tab
```

Dictionary, read locally with `sdef /System/Cryptexes/App/System/Applications/Safari.app` (Safari 27.0.1) [V]:
- `window` gets `current tab` and `tab` elements. `tab`: `source` (r), `URL`, `index` (r), `text` (r), `visible` (r), `name` (r), hidden `pid` (r, "WebContent process backing the tab"), commands `do JavaScript`, `close`, `email contents`, `search the web`.
- `document`: `source`, `URL`, `text`, `do JavaScript`.
- `do JavaScript` takes text, optional `in` (tab or document), result type `any`.
- Other commands: `add reading list item`, `show bookmarks`, plus hidden/private ones (`dispatch message to extension`, `sync all plist to disk`...) gated by private access groups, so Rick cannot use them.
- **No** screenshot, download, dialog, wait, profile, or private-window property in the dictionary. **No stable tab id** (only `index`), which matches Cua's warning.

Findings:
| Question | Answer | Label |
|---|---|---|
| Can an app prompt or enable "Allow JavaScript from Apple Events"? | I found no API. Apple lists it as a user setting in Safari Settings > Developer. A DTS engineer (July 2026, Safari 26.5 / macOS 26.5.1) says: tick it in Developer settings, fully quit and relaunch Safari, then allow Safari under Automation. Older reports say writing the defaults key "runs but Safari ignores it" and treat that as intentional protection (Elastic flags it as an attack technique). Rick must not try to flip it by defaults or UI scripting; ask the user to tick it. | V (setting exists, user-driven) + S (defaults write ineffective, 2017-2018 era) + U (nothing found for macOS 27 specifically) |
| TCC | Automation prompt appears on first Apple Event to Safari. Rick already has the entitlement; needs a Safari-aware usage string. Revocable in Privacy & Security > Automation. | V (entitlement doc, DTS thread) |
| Reaches signed-in pages? | Yes: it targets the user's real tabs, cookies and all. Third-party README says "the Safari you're already logged into". | S |
| Reset by updates? | No source says it resets (only "Allow unsigned extensions" resets on quit, Apple doc). Whether a Safari or macOS update clears the JS-from-Apple-Events switch: not found. | U |
| CSP | One third-party maintainer says AppleScript-only mode is "often blocked" on strict-CSP sites and an extension bypasses via MAIN world. Not measured by me. | S / U |
| Isolated world, cross-origin iframes, shadow DOM | `do JavaScript` runs in the page. Cross-origin iframes unreachable from page JS (maintainer needs the extension for `frameId`). Closed shadow DOM invisible without extension. Open shadow roots and same-origin frames can be walked in page JS. | S / U |
| Return size, async/await, Promise | Not documented. The sdef says result `any` and nothing else. Must be measured. | U |
| Background tabs and windows | `do JavaScript ... in tab N of window M` addresses non-front tabs by index. Third-party README claims it never activates Safari. Index drift if the user reorders tabs. Whether a non-visible tab runs JS on time (timer throttling) is untested. | S / U |
| Private Browsing | Third party: "not as a supported mode, untested". | S |
| Profiles | Dictionary has no profile property. Apple forum question about choosing a profile (Jan 2024) has zero replies. UiPath says its Safari extension "does not support multiple profiles". | V (sdef) / U |

Verdict: cheap, reaches sign-ins, fully app-callable once the user ticks one switch. Weak on refs, trusted input, frames, waits, dialogs, tab identity. **Good as bootstrap and as a cross-check; poor as the product.**

### 3.2 Route B: safaridriver / WebDriver, and Safari 27's `safaridriver --mcp`

```
 Rick --spawn stdio--> /usr/bin/safaridriver --mcp  ---> Safari
                                                          |
                              NEW automation window  <----+   orange Smart Search field,
                              clean slate, no AutoFill      "controlled by agent" banner,
                              no history, no sign-ins       glass pane over the window
```

Local facts [V]: macOS 27.0.1 (26A434), Safari 27.0.1, `safaridriver --version` = "Included with Safari 27.0.1 (22625.1.29.11.28)". `safaridriver --help` lists `--bidi` (WebDriver BiDi websocket port), `--enable`, `--diagnose`, `--mcp` ("Run as an MCP server using stdio transport"). `man safaridriver`: `--enable` "checks Enable Remote Automation in Safari's Develop menu. The user must authenticate via password." (the man page is older text, does not mention `--mcp`).

Apple primary [V]:
- *About WebDriver for Safari*: sessions are "confined to special automation windows that are isolated from normal browsing windows, user settings, and preferences... Like a private browsing session, an automation session always starts from a clean slate. It can't access Safari's browsing history, AutoFill data, or other sensitive information." Safari puts a "transparent glass pane" over the automation window that catches mouse, keyboard and resize. "Only one Safari browser instance can be active at any given time, and only one WebDriver session at a time can be attached to the browser instance." `https://developer.apple.com/documentation/webkit/about-webdriver-for-safari`
- *Connecting an AI agent to Safari* (Safari 27+): tick "Allow remote automation and external agents" in Developer settings (after "Show features for web developers"). The agent "opens a new window", a banner shows the agent controls it. 17 tools: `browser_console_messages`, `browser_dialogs`, `close_tab`, `create_tab`, `evaluate_javascript`, `get_network_request`, `get_page_content` (Markdown/HTML/JSON), `list_network_requests`, `list_tabs`, `navigate_to_url`, `page_info`, `page_interactions` (click, type, scroll, hover, key press in sequence), `screenshot` (PNG), `set_emulated_media`, `set_viewport_size`, `switch_tab`, `wait_for_navigation`. Calls before the first window exists "may return an error". `https://developer.apple.com/documentation/safari-developer-tools/connecting-an-ai-agent-to-safari.md`
- WebKit blog: server "runs entirely on your local machine... does not have access to your personal information in Safari (e.g. AutoFill or other browser activity)". `https://webkit.org/blog/18136/introducing-the-safari-mcp-server-for-web-developers/` and `https://webkit.org/blog/18325/webkit-features-for-safari-27-0/` (27.0 notes also say WebDriver gains Digital Credentials API support).
- *Enable WebDriver on macOS*: Developer settings checkbox or `safaridriver --enable` ("may need sudo" when upgrading). `https://developer.apple.com/documentation/safari-developer-tools/macos-enabling-webdriver.md`

Not verified / third party:
- Whether the MCP window is exactly the classic isolated automation window and whether it shows the glass pane: the MCP doc says "banner", the classic doc says "glass pane". **U** (test T2).
- `page_interactions` argument shape (CSS selector? coordinates? snapshot ref?): not in the docs I read. **U**. Matters a lot for ref-based Rick tools.
- Third-party maintainer claims pages see `navigator.webdriver === true` under Apple's server, network inspection is read-only, no storage mocking. **S**.
- Whether `--enable` also sets the new "external agents" flag: **U**.
- Passkey/virtual authenticator support in Safari's WebDriver: Selenium issue #14142 says missing, a Java API page lists Safari. Conflicting. **U**.
- Multiple concurrent sessions: Apple says one. Rick-side serialization needed. **V**.

Verdict: **excellent for "browse the public web in a clean browser" and the easiest Safari integration (Rick already has an MCP stdio client)**. It cannot use the user's sign-ins by design, so it does not answer the owner's main goal. Because tools are only 17 and each schema costs context, Rick should wrap 4-6 of them into its own tool with small schemas (8K Apple window).

### 3.3 Route C: Safari Web Extension bundled with Rick (+ native bridge)

```
  Safari tab (user's real session, cookies, sign-ins)
     |  content script (all_frames, open shadow roots, snapshot + refs + DOM events)
     v  runtime.sendMessage
  background script / event page (MV3, non-persistent)
     |  browser.runtime.sendNativeMessage / connectNative       (content scripts CANNOT call native)
     v
  Safari App Extension (appex, sandboxed, ships inside Rick.app)   NSExtensionRequestHandling.beginRequest
     |  app group container / XPC / unix socket     <-- NOT specified by Apple, must be designed
     v
  Rick.app (unsandboxed, Developer ID)        <-- reverse: SFSafariApplication.dispatchMessage(...)
```

Distribution and enabling [V]:
- Apple doc: "you can sign and notarize your extension's app with a Developer ID to distribute it outside the Mac App Store." `https://developer.apple.com/documentation/safariservices/distributing-your-safari-web-extension.md`
- Apple systems engineer, April 2025: "Support for Developer ID-signed and notarized Safari Web Extensions was introduced in Safari 18.4 for macOS." Before that the user needed "Allow unsigned extensions". `https://developer.apple.com/forums/thread/782005`. macOS 27 ships Safari 27, so this is satisfied.
- Not App Store. "Allow unsigned extensions" is only for dev builds and resets on every Safari quit (Apple doc). A third-party README reports a macOS 27.0 bug where an unsigned extension did not appear until the app was rebuilt (S). Developer ID builds should not need that path (verify, T4).
- User enables it in Safari > Settings > Extensions, and with Profiles must enable it per profile (Settings > Profiles > Extensions). `https://developer.apple.com/documentation/safariservices/running-your-safari-web-extension.md`
- Rick can read state with `SFSafariExtensionManager.getStateOfExtension(withIdentifier:)` and can open the extension's pane with `SFSafariApplication.showPreferencesForExtension` (the doc page says "Safari app extension"; whether it works for web extensions: U). I found **no API to enable the extension or grant site access programmatically**. So: user does it, once.
- Per-site consent [V]: when the user visits a page not yet granted, Safari shows a badge; the user clicks the toolbar button and picks once / for the day / all websites / deny. Settings > Websites lets them set Ask/Allow/Deny per site. In Safari 17+, granting a site grants it across all profiles, private browsing and no-profile. `https://developer.apple.com/documentation/safariservices/managing-safari-web-extension-permissions.md`. UiPath's shipping extension tells users to pick "Always Allow on Every Website" and optionally "Allow Private Browsing" (S).
- Rick must NOT automate Safari's permission grant UI. Treat that click as the user's.

API surface in Safari [V, Apple compat page `.../assessing-your-safari-web-extension-s-browser-compatibility.md`]:
- Works: `chrome.*` and `browser.*`, promises, MV2 and MV3, `scripting.executeScript/insertCSS` (minus `injectImmediately`, `allFrames`/`frameIds` for CSS), `scripting.registerContentScripts` (16.4+), `tabs.captureVisibleTab` (no `<all_urls>` needed), `tabs.executeScript`, `webNavigation` (minus `onHistoryStateUpdated`, `onCreatedNavigationTarget`, `onReferenceFragmentUpdated`, `onTabReplaced`), `webRequest` on macOS **non-blocking only**, `declarativeNetRequest` (content blocking doc), `windows.create/update/remove` on macOS, `storage` 5 MB (unlimited opt-in), `devtools` pages, `externally_connectable` (no `ids`). Safari 27.0 adds `runtime.getDocumentId()` and reports uncaught exceptions in extension scripts (WebKit 27.0 notes).
- Missing or weak: `tabs.move`, `tabs.highlighted`, `webRequestBlocking`, `identity`, `cookies.onChanged`, zoom control. `onHistoryStateUpdated` missing means SPA route changes need your own `pushState`/`popstate` hook in the content script.
- `scripting.executeScript` `world: "MAIN"`, `downloads`, `debugger`, `tabs.create({active:false})`, closed shadow root access, cross-origin frame behavior: **not confirmed** in anything I could fetch (MDN fetch returned no Safari table). **U**, test T4.
- Content scripts cannot message native. Only background or extension pages can; Apple says Safari "ignores the `application.id`" and routes to the containing app's native app extension. `https://developer.apple.com/documentation/safariservices/messaging-between-the-app-and-javascript-in-a-safari-web-extension.md`
- App to extension: `SFSafariApplication.dispatchMessage(withName:toExtensionWithIdentifier:userInfo:)` plus `connectNative` port in JS (macOS only). Profile id arrives as `SFExtensionProfileKey` (Safari 17+), so the bridge can tell which profile a message came from.
- What Apple does not say: how the appex hands the message to the *running Rick process*. Apple points to app groups for shared data. A local socket or XPC from the sandboxed appex, and a WebSocket from the extension background page to `127.0.0.1`, are both plausible and both **U**. This is the single biggest technical risk.

Capabilities against the "trusted input" gap:
- Content scripts produce untrusted events (`isTrusted: false`). That is the same quality Rick's current `browser click` already uses (`input_route: dom_event`), and Cua says the same about Chrome's explicit DOM click. For sites that reject synthetic events, escalate to Lane 3 (AX press, or `postToPid` CGEvent).
- Screenshots: `captureVisibleTab` captures only the visible active tab of a window (MDN, S). Background-tab screenshots: not possible this way. ScreenCaptureKit of the Safari window (already in Rick) covers the visible tab.

Shipping examples (honest list):
- **UiPath "Browser Automation" for Safari**: commercial automation product, Mac App Store, native host installed with it, "does not support multiple profiles", "cannot access file URLs", asks for Always Allow on Every Website; accessibility permission only for Hardware Events mode. This proves the architecture works at product scale, but it is App Store, not Developer ID. [S] `https://docs.uipath.com/studio/standalone/2025.10/user-guide/extension-for-safari`
- **achiya-automation/safari-mcp**: open-source, 98 tools, AppleScript engine plus optional extension, claims no foreground activation and real logins. Extension requires an Xcode build with a free dev account, unsigned-extension toggle, resets each Safari restart. Self-reported benchmarks, a paid-support maintainer. [S] `https://github.com/achiya-automation/safari-mcp`
- **Lyosis/claudeForSafari**: community Safari extension + Node bridge for Claude Desktop, 0 stars, June 2026. [S, via search summary only]
- I found **no** Developer ID shipping agent product built on a Safari extension. **U** (absence of evidence).
- Anthropic's own Claude in Chrome is Chrome-only (help center, per search summary). [S]

Profiles, Private Browsing: needs per-profile enable and an explicit "Allow in Private Browsing" the user must tick; site grants carry across (Apple). UiPath says no multi-profile. Rick must treat "which profile is this tab in" as unknown unless it reads `SFExtensionProfileKey`.

Verdict: **this is the strongest route to signed-in, background, frames, shadow DOM, SPA, uploads, multi-tab**, with Apple's blessing for Developer ID. It is also the most work (L) and has two user-facing setup steps (enable extension, grant sites) and one unproven bridge. It does not need the App Store.

### 3.4 Route D: Accessibility on Safari

- Safari exposes web content through AX; Rick's `SetOfMarks.swift:126` already treats `AXWebArea` as a container. Cua notes Safari returns an empty tree when backgrounded unless `AXWindows` is used, and that WebKit can self-activate on `AXSelectedText` writes (local source, V).
- Per the ladder: AX action first (`AXPress`, `AXValue` set), then window-local `CGEvent` via `SLEventPostToPid`, then PID keyboard with proof, else refuse. Peekaboo 4.8.0 added Safari-aware background wheel scrolling (V, local). Cua says Cmd-L steals focus (V, local).
- Whether the AX tree of a Safari page on macOS 27.0.1 is rich enough (link names, roles, input values, huge-page truncation, text-in-iframe) and whether the actions work in a fully occluded background window: **U**. Test T5.
- Limits that apply regardless: AX refs are not DOM-stable, large pages get partial trees (Peekaboo "partial-tree limits"), no network or load events, no file chooser content.
- macOS 27 renamed the Accessibility pane to "Device Control and Data Access" (S, one README). Rick's permission UI text may need a check.

Verdict: indispensable fallback and the only route to native Safari surfaces (permission bubbles, file pickers, download popover, passkey sheets). Not enough alone as a DOM engine.

### 3.5 Route E: Apple's new things and Rick-owned WebKit

| Item | Finding | Label |
|---|---|---|
| Safari 27 MCP server | Shipped in Safari 27.0 (stable), previewed in Technology Preview 247 (July 2026). See 3.2. | V |
| Safari 27 Web Inspector | Color contrast in picker, redirect chains in Network. Nothing agent-specific beyond MCP. | V |
| WebMCP (`navigator.modelContext`) | Not in Safari. WebKit standards position reported as opposed, Chrome has it behind a flag. Not usable by Rick on Safari. | S |
| App Intents for Safari | A third-party directory says Safari exposes App Intents to the new Siri. No Apple primary page found. Rick has no App Intents today (`project.yml:57`). | S / U |
| Safari 27 consumer features | Tab grouping, Notify Me, parental Ask to Browse; none are agent APIs. | S |
| WWDC26 Safari Web Extension Packager | App Store Connect packaging with no Xcode. Irrelevant to Developer ID. `https://developer.apple.com/videos/play/wwdc2026/204/` | V |
| `WebPage` (SwiftUI WebKit) | macOS 26+. `callJavaScript` runs "as an async JavaScript function" with optional frame and `WKContentWorld`; `load()` returns an AsyncSequence of navigation events; `isLoading`, `estimatedProgress`; `NavigationDeciding`; `DialogPresenting` incl. `FileInputPromptResult`; `exported(as:)` for PDF and web archive; `configuration.websiteDataStore = .nonPersistent()`. `https://developer.apple.com/documentation/webkit/webpage.md` | V |
| Persistent own profile | `WKWebsiteDataStore(forIdentifier:)` gives a persistent "profile" store, `httpCookieStore` exists. `https://developer.apple.com/documentation/webkit/wkwebsitedatastore.md` | V |
| Web extensions inside Rick's own web view | `WKWebExtensionController` macOS 15.4+ lets an app load web extensions into its own `WKWebView`. Means the same content script could run in a Rick-owned browser. `https://developer.apple.com/documentation/webkit/wkwebextensioncontroller.md` | V (API exists) / U (quality) |
| Importing Safari sessions into Rick's web view | No Apple API. Cookie files sit in protected Safari data and need Full Disk Access; I did not look. Recommend NOT doing this (security and trust cost far above value). Sign in inside Rick once instead. | U |
| Passkeys in an embedded web view | Only for services listed as the app's associated domains ("Your app can't use passkeys to authenticate for services that you haven't configured"). Rick cannot be associated with arbitrary sites, so passkeys will not work in Rick's own browser. `https://developer.apple.com/documentation/authenticationservices/supporting-passkeys.md` | V |

Verdict for the owned browser: easiest to drive well (Rick owns the process, can inject isolated-world scripts, handle dialogs and file prompts, screenshot, even deliver real `NSEvent`s to its own view, though that last part is plausible not verified), runs fully in the background, and never touches the user's Safari. Cost: no sign-ins from Safari, no passkeys, extra login friction, "bot-like" fingerprint risk. Good for research tasks and for flows where the user signs in once inside Rick.

### 3.6 Passkeys, autofill, passwords

- Safari's own agent lane has no AutoFill access by design (WebKit blog, V).
- Passkey and password-manager sheets are system UI that needs Touch ID or an explicit confirmation (Apple passkey doc, V). Do not automate them. Correct behavior: Rick detects a login wall, pauses, hands control to the user ("take over"), resumes after the user finishes.
- With the extension or Apple Events, Rick *can read the page DOM after AutoFill fills it*, including `input.value` of password fields. Required rule: never read or transmit values of `type=password` or fields Rick classes as secure (`ComputerSafety.isPasswordLike`, `states.protected`), never put them in model context or logs. A prompt-injected page could ask Rick to exfiltrate.
- Treat all page text as untrusted (already Rick's rule). Content script output must carry the same "untrusted page snapshot" wrapper Rick uses today.
- Safari's WebDriver virtual authenticators: conflicting evidence, unverified (S/U).

---

## 4. Matrix: route vs Rick's needs

Codes: **Y** yes, **P** partial, **N** no, **U** unverified. CDP column = Chrome via Cua, for comparison, taken from the Cua docs in Ref where stated, otherwise **U** (I did not re-verify CDP from memory).
Columns: **AE** Apple Events, **WD** safaridriver / Safari MCP, **EXT** Safari extension + bridge, **AX** Accessibility + postToPid, **OWN** Rick-owned WebPage, **CDP** Chrome via Cua.

| Need | AE | WD / MCP | EXT | AX | OWN | CDP (Chrome) |
|---|---|---|---|---|---|---|
| Navigate to URL | Y (set `URL`; sdef V) | Y (`navigate_to_url`) | Y (tabs API) | P (Cmd-L steals focus) | Y | Y |
| Read page as structured text / refs | P (own injected script; `text`, `source` built in) | P (`get_page_content` text/HTML/JSON; ref scheme U) | Y (own snapshot, port of `semantic_v2`) | P (AX tree, quality U) | Y | Y (`semantic_v2` refs) |
| Click | P (JS click, untrusted) | Y (`page_interactions`; trust level U) | P (untrusted DOM event; same as Rick today) | Y (AXPress) / P (pointer) | Y (can be trusted, U) | Y (DOM click; trusted refuses in bg) |
| Type | P (set value + events, framework-fragile) | Y (`page_interactions`) | P (untrusted input events) | P (AXValue set; Safari may self-activate) | Y | Y |
| Select / dropdown | P (JS) | U | P (JS; Safari 27 customizable select helps) | P (AX) | Y | U |
| Scroll | Y (JS) | Y | Y | P (wheel dispatch, Peekaboo 4.8.0) | Y | U |
| Upload files | P (DataTransfer trick, S) | U (REST WebDriver has it; MCP tool list does not) | P (DataTransfer, S) | P (file picker via AX, native sheet) | Y (`FileInputPromptResult`) | Y (`upload` action) |
| Downloads | U (no API; watch folder) | U | U (`downloads` API not confirmed) | P (popover / folder watch) | Y (WebKit download delegate, U here) | N (native surface per Cua) |
| JS dialogs | N (no API) | Y (`browser_dialogs`) | P (hook alert in MAIN world, U) | P (sheets via AX) | Y (`DialogPresenting`) | P (engine adapter lists dialogs) |
| Multi-tab | P (index only, no stable id) | Y (`list/create/switch/close`) | Y (tabs API) | P (tab buttons) | P (own tabs) | Y (`tab_id`) |
| Wait for load | P (poll `readyState`) | Y (`wait_for_navigation`) | Y (tabs.onUpdated, webNavigation) | N | Y (`navigations`, `isLoading`) | U |
| Wait for network idle | N | P (`list_network_requests`, compute idle) | P (`webRequest` observe only) | N | P (no network API found; hook fetch) | U |
| Screenshot | P (ScreenCaptureKit of window) | Y (`screenshot` PNG) | P (`captureVisibleTab`, visible tab only) | P (ScreenCaptureKit) | Y (export) | U |
| Uses user's sign-ins | Y (S) | **N** (V: isolated, clean slate) | Y (V design; user grants sites) | Y (it is the real Safari) | N (own store; user signs in again) | Y with existing-profile grant + Chrome prompt (V local doc) |
| Works in background, no focus steal | P (S: no activate; U on 27) | N (own window, glass pane, banner) | P (no focus needed; throttled bg tabs U) | P (AX yes; Safari self-activates on some writes, V local) | Y | Y (documented) |
| User keeps using Safari meanwhile | P (can change visible tab if misused) | Y (separate window, one session only) | Y (own tab or window) | P (shared focus risk) | Y | Y |
| SPA | Y | Y | Y (need own pushState hook, `onHistoryStateUpdated` missing, V) | P | Y | Y |
| Iframes | P (same-origin only) | U | Y (all_frames; cross-origin via per-frame script, U) | P | Y (frame param V) | U |
| Shadow DOM | P (open only) | P (open only via JS) | P (open Y; closed U) | P (AX flattens) | P (open Y) | U |
| Stop + approval before risky actions | Y (Rick gate; cannot recall an in-flight script) | Y (Rick gate; Apple glass pane lets user break session) | Y (needs kill switch over the bridge) | Y (existing) | Y | Y |
| No manual user setup | N (tick JS switch + Automation prompt) | N (tick remote automation; admin password for `--enable`) | N (enable ext, grant sites, per profile) | Y (Accessibility already granted) | Y | N (remote debugging toggle + prompt) |
| Works if default browser is not Safari | Y (Safari still installed) | Y | Y (only for sign-ins held in Safari) | Y | Y | n/a |

Reading the matrix:
```
        sign-ins   background   trusted-ish input   refs/frames   setup cost
  AE      Y          P            P                   P             S
  WD      N          N            Y                   P             S
  EXT     Y          P            P                   Y             L
  AX      Y          P            Y                   P             have
  OWN     N*         Y            Y                   Y             M
  CDP     Y**        Y            Y                   Y             have
  * sign in once inside Rick     ** after user grants remote debugging
```

---

## 5. Recommendation

```
  Task arrives
     |
     +-- needs user's signed-in session? --yes--> which browser holds it?
     |                                              |-- Chrome/Edge/Brave -> CDP via Cua (existing)
     |                                              |-- Safari  -> EXT (if installed+granted)
     |                                              |             else AX/Cua + ask user to enable ext
     |                                              '-- other (Firefox, Arc) -> AX only, tell the user
     |
     '-- public web only ------------> Safari MCP isolated window (Lane 1)
                                         or OWN WebPage if an invisible background run is needed
   native surfaces (prompts, pickers, passkey sheet) -> AX / Cua, user takes over for credentials
```

Is Safari good enough to be primary? **No, not today.** It becomes primary-grade only after the extension lane is built and proven, and even then it equals "Chrome via CDP minus trusted input, minus guaranteed background, plus more setup". The owner's belief about "enough freedom" is half right: Apple allows the *extension* path outside the App Store and ships an agent lane, but it will not let Rick skip the user toggles, will not give signed-in sessions to its own agent lane, and offers no CDP-grade trusted input.

What breaks and what needs a fallback:
- Extension route: user disables it, Safari not running, tab in a profile where it is off, site not granted, Private window not allowed, background tab throttled, bridge down. Fallback: Lane 3 AX with a clear message.
- WD lane: one session at a time, `navigator.webdriver` flag may trip bot walls (S), no sign-ins. Fallback: OWN lane.
- Apple Events: switch off, TCC denied, tab index drift. Fallback: say so and ask the user to tick it, or switch lane.
- Untrusted events rejected by a site: fallback to AX press or CGEvent per the ladder.
- Sensitive flows (login, payment, passkey): hand to the user.

Compared with Chrome via CDP: Chrome has a documented exact-window binding, refs with click/type/upload, background posture, and a user-approved existing-profile path (with an "Allow remote debugging?" prompt per connection, V local doc). Safari's equivalent is the extension, which is more setup but gives frames and shadow DOM; it has no trusted-input path. Chrome is better for hostile or heavily scripted sites. Safari is better as "already installed, already signed in, lowest battery cost" (claims about power are S, unmeasured).

Users whose default browser is not Safari: detect with `NSWorkspace.shared.urlForApplication(toOpen: https URL)`, route by bundle id. Do not change their default. The Safari lanes still work for anything not needing sign-ins (Lane 1 needs nothing but the Safari that ships with macOS 27). A Chrome user's sign-ins live in Chrome, so the task goes to the CDP lane there; do not ask them to sign in again inside Safari. Firefox and Arc: AX only (Cua refuses typed routes).

Effort (S under 2 days, M about a week, L multi-week), matching the Ref audit's scale:
| Piece | Effort |
|---|---|
| Lane 1: wrap Safari MCP (spawn, 4-6 compact tools, consent text, one-session guard, Stop kills the child) | S |
| Apple Events probe tool (read tab list, URL, text, one JS call) + usage-string update + Settings guidance | S |
| AX/Cua Safari awareness (AXWebArea reads, background proof) | S |
| Lane 4: Rick-owned `WebPage` browser with persistent store, dialogs, upload, snapshot port | M |
| Lane 2: extension + appex + bridge + snapshot engine + notarized pipeline + enable UX + tests | L |
| Full parity with the current 6-op browser contract on Safari extension | L |

---

## 6. Test list for the owner to approve (short, real machine, macOS 27.0.1 / Safari 27.0.1)

Each step touches Safari or its settings, so each needs the owner's explicit OK. Stop at any failure; the answers decide the plan.

```
 T1 read-only      T2 isolation      T3 Apple Events     T4 extension (decisive)   T5 AX
 --------------    --------------    ----------------    ----------------------    ----------
 tools/list        sign-ins?         JS in real tab      Dev ID app + ext          tree quality
 no session        focus?            CSP/async/size      grant, bridge, bg tab     bg press
```

1. **T1 (5 min, S):** Pipe `initialize` and `tools/list` into `/usr/bin/safaridriver --mcp` from a terminal. Record exact tool names and the input schema of `page_interactions` (selector vs ref vs coordinates). Check whether Safari launches.
2. **T2 (15 min, S):** Owner ticks "Allow remote automation and external agents". With a throwaway MCP client: `create_tab` on a public page, then visit a site where the owner is signed in in normal Safari and confirm Rick's window is NOT signed in. While the owner works in another app, watch focus, window visibility, glass pane vs banner, and `navigator.webdriver`. Confirm the owner's normal windows are untouched.
3. **T3 (20 min, S):** Owner ticks "Allow JavaScript from Apple Events", quits and relaunches Safari. A tiny signed Rick test build sends `do JavaScript` to a background tab of a harmless page. Record: the TCC prompt text, return of a Promise/`async` result, a 100 KB / 5 MB return, a strict-CSP page, a Private window, a second Profile window, tab-index drift when the owner reorders, and that Safari never comes forward.
4. **T4 (1-2 days, M, decides the L investment):** Build a hello-world Developer ID signed and notarized app with a Safari web extension (content script that returns a ref'd snapshot and performs one DOM click, `world:"MAIN"` probe, `tabs.create({active:false})`, `captureVisibleTab`). On this Mac: does a clean install need "Allow unsigned extensions"? What are the enable and per-site grant steps? Does a native round-trip reach the running unsandboxed Rick via app group or local socket (and does a WebSocket to `127.0.0.1` from the background page work)? Does it survive Safari quit and relaunch, a second Profile, a Private window? How often does the MV3 background page suspend?
5. **T5 (20 min, S):** With Cua `get_window_state` on a Safari window: AXWebArea depth, link and field names, truncation on a long page; then AXPress a link in a fully occluded Safari window while another app is frontmost. Record focus changes.
6. **T6 (half day, M, optional):** Minimal SwiftUI `WebPage` with a persistent `WKWebsiteDataStore(forIdentifier:)`: sign in once, `callJavaScript`, file input via `DialogPresenting`, a passkey attempt (expected to fail).

---

## 7. Evidence index

Verified, Apple primary or local (fetched or run 2026-11-01):
- Local: `sw_vers` (macOS 27.0.1, 26A434); Safari 27.0.1; `safaridriver --version/--help`; `man safaridriver`; `sdef` of `/System/Cryptexes/App/System/Applications/Safari.app`; Rick and Ref files named in sections 1-2.
- https://developer.apple.com/documentation/safari-developer-tools/connecting-an-ai-agent-to-safari.md
- https://developer.apple.com/documentation/webkit/about-webdriver-for-safari.md
- https://developer.apple.com/documentation/safari-developer-tools/macos-enabling-webdriver.md
- https://developer.apple.com/documentation/safari-developer-tools/developer-settings.md
- https://support.apple.com/guide/safari-developer/dev39df999c1/mac (Develop menu: "do JavaScript ... in any website (global access)")
- https://webkit.org/blog/18325/webkit-features-for-safari-27-0/ and https://webkit.org/blog/18136/introducing-the-safari-mcp-server-for-web-developers/
- https://developer.apple.com/documentation/safariservices/distributing-your-safari-web-extension.md
- https://developer.apple.com/forums/thread/782005 (Developer ID extensions from Safari 18.4, April 2025)
- https://developer.apple.com/documentation/safariservices/messaging-between-the-app-and-javascript-in-a-safari-web-extension.md
- https://developer.apple.com/documentation/safariservices/assessing-your-safari-web-extension-s-browser-compatibility.md
- https://developer.apple.com/documentation/safariservices/managing-safari-web-extension-permissions.md
- https://developer.apple.com/documentation/safariservices/running-your-safari-web-extension.md
- https://developer.apple.com/documentation/safariservices/sfsafariextensionmanager.md
- https://developer.apple.com/documentation/webkit/webpage.md, wkwebsitedatastore.md, wkwebextensioncontroller.md
- https://developer.apple.com/documentation/authenticationservices/supporting-passkeys.md
- https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.automation.apple-events.md
- https://developer.apple.com/forums/thread/836299 (DTS, Safari 26.5, July 2026: JS-from-Apple-Events switch still gates `do JavaScript`)
- https://developer.apple.com/videos/play/wwdc2026/204/ (WWDC26, no agent or SwiftUI WebKit content)

Secondary (third party or self-reported):
- https://github.com/achiya-automation/safari-mcp (README: CSP, shadow DOM, frames, upload, no-activate claims, macOS 27 notes, Apple MCP comparison)
- https://ai.rud.is/posts/2026-07-02-safari-now-has-a-built-in-mcp-server-and-its-actually-good
- https://www.ithinkdiff.com/safari-27-adds-an-mcp-server-for-ai-coding-agents-like-claude-code/
- https://docs.uipath.com/studio/standalone/2025.10/user-guide/extension-for-safari
- https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/captureVisibleTab
- WebMCP status roundups (dev.to, mcpbundles, studiomeyer) found via search
- macOS 27 Siri/App Intents coverage (elephas.app, ithinkdiff, macworld) found via search
- https://github.com/seleniumhq/selenium/issues/14142 (virtual authenticator, Safari)
- Community Lyosis/claudeForSafari (search summary only)

Unverified (nothing found or conflicting): `page_interactions` argument shape; whether MCP uses the glass pane; `do JavaScript` return size, async handling, CSP behavior on macOS 27; whether updates reset the JS-from-Apple-Events switch; `world: "MAIN"`, `downloads`, `tabs.create active:false`, closed shadow roots, cross-origin frame behavior in Safari's extension APIs; appex to running-Rick transport; App Intents for Safari primary doc; Safari WebDriver passkey virtual authenticators; AX tree quality of Safari 27 pages; any Developer ID agent product built on a Safari extension.
