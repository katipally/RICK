# Rick design audit (read-only)

Date: 2026-11-01. Nothing in the project was edited, built or run.
Legend: [V] verified in code (file:line given). [I] my inference, labeled. "RICK/" = /Users/yashwanthreddy/Desktop/Project-RICK/RICK. All Swift paths below are under RICK/App/ unless prefixed Packages/.

Short version of what Rick looks like:

```
 screen top edge
 =====================================================  menu bar (covered by notch window)
        ___________[ black notch / camera ]___________
       /  home  history   (camera)       settings     \   <- open panel header, 32pt-ish tall
      |                                                |
      |   Good evening, Name.            (greeting)    |   dark glass body, black at top
      |   ...or Rick's reply as BARE text, no bubble   |   fading to glass at bottom
      |   [ tool row  v ]                              |
       \______________________________________________/
              ( + )( Ask Rick...              )( mic )     <- floating Liquid Glass pill, 10pt below
```

---------------------------------------------------------------------------

# PART 1: Rick design system

## 0. Source map and what does NOT exist

[V] UI code is 7,444 lines of Swift in App/ (App/Views, App/Notch, App/Chat, App/Voice). Theme tokens live in App/Views/Theme.swift and App/Views/Motion.swift.
[V] There is NO asset catalog. `find` found zero `.xcassets`, `.appiconset`, `.icns`, `.png`, `.jpg`, `.svg`, `.pdf` in RICK/ outside Vendor/Ref. project.yml sources only `App` (project.yml:15-17) and Rick.xcodeproj/project.pbxproj:605 and :643 set `ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon` but no AppIcon exists on disk. So: no Rick logo, no custom mark, no app icon source, no accent color asset.
[V] The menu bar item is plain text: `status.button?.title = "Rick"` (App/RickApp.swift:38).
[V] No screenshots of the real app are in the repo. README.md has no image references. RICK/dist/ is empty (only .DS_Store). /tmp/rick-desktop-live.png (named in README) does not exist. build/evaluation/ holds only logs and json. A debug-index copy exists at ~/Library/Developer/Xcode/DerivedData/Rick-fkzjgopyhfkalmgirjpzqfifspyl/Index.noindex/Build/Products/Debug/Rick.app (index build, not a visual source; I did not open it).
[V] Because there is no screenshot, any pixel look of glass is derived from code, not seen. Treat glass rendering as [I].
[V] The app forces dark: `.preferredColorScheme(.dark)` (App/Notch/NotchView.swift:155). No light-mode values exist anywhere. The only "light" content is the Settings/system controls inheriting dark.

## 1. Colors

All tokens: App/Views/Theme.swift. SwiftUI Color(red:green:blue:) is sRGB. Hex = round(value*255).

### 1a. Semantic palette [V] Theme.swift:49-53
| token | SwiftUI | hex | rgb | use |
|---|---|---|---|---|
| rickError | (1.0, 0.45, 0.45) | #FF7373 | 255,115,115 | errors, failed tool, failure icon |
| rickSuccess | (0.4, 0.85, 0.5) | #66D980 | 102,217,128 | done, granted, ready |
| rickWarning | (1.0, 0.75, 0.3) | #FFBF4D | 255,191,77 | denied, approval attention, high risk, notices |
| rickAccent | (0.3, 0.55, 1.0) | #4D8CFF | 77,140,255 | send button tint, voice bars, toggle on, Add bubble, normal-risk Allow |
| rickLink | (0.4, 0.7, 1.0) | #66B3FF | 102,179,255 | markdown links, text-button actions |

Dark only. No light variants exist.

### 1b. Surfaces (white at opacity over the dark body) [V] Theme.swift:81-86
| token | value | CSS |
|---|---|---|
| rickSurface | white 8% | rgba(255,255,255,.08) |
| rickSurfaceHover | white 13% | rgba(255,255,255,.13) |
| rickSurfaceActive | white 15% (user bubble, selected, switch off track) | rgba(255,255,255,.15) |
| rickStroke | white 10% hairline | rgba(255,255,255,.10) |

### 1c. Text [V] Theme.swift:93-97
| token | CSS |
|---|---|
| rickTextPrimary | rgba(255,255,255,.92) |
| rickTextSecondary | rgba(255,255,255,.65) |
| rickTextTertiary | rgba(255,255,255,.58) |
Pure `.white` is used for: greeting (HomeView.swift:306), selected tab icon (NotchView.swift:287), search-match highlight (HistoryView.swift:203), switch thumb (RickToggleStyle.swift:42). `.black` is used for the attention badge icon (NotchView.swift:243).

### 1d. Other literals [V]
- Markdown inline code text: (0.85, 0.9, 1.0) = #D9E6FF, background rickSurface (MarkdownTheme.swift:16-17).
- Approval detail box background: black 30% (PillContent.swift:290).
- Notch black strip: pure #000 (NotchSurface.swift:107).
- Notch body gradient over glass: black stops 1.0 @0, 0.88 @0.2, 0.52 @0.58, 0.12 @1 (NotchSurface.swift:108-113).
- Reduce Transparency fallbacks: notch fill white 0.075 = #131313 (NotchSurface.swift:100); glass fallback fill white 0.15 = #262626 plus rickStroke (NotchSurface.swift:49-50).
- Glass default scrim when untinted: black 50% (NotchSurface.swift:58). Comment says it keeps 4.5:1 text contrast over white backdrop.
- Hit-test fill: black 2% (NotchSurface.swift:7), invisible, ignore for design.
- Preview-only wallpaper gradient white .25 to white .7 (NotchSurface.swift:134), not shipped.

### 1e. Computer-use overlay colors [V] Packages/RickKit/Sources/RChat/DesktopOverlay.swift
These are AppKit, drawn outside the notch, and do NOT use rickAccent.
- Cursor halo fill (0.43, 0.42, 1.0) = #6E6BFF at alpha .06 idle / .20 on click (line 123). Click ring stroke (0.66, 0.66, 1.0) = #A8A8FF at .7, 1.5pt (126-127).
- Arrow gradient top (0.48, 0.51, 1.0) = #7A82FF to bottom (0.23, 0.24, 0.72) = #3B3DB8 (147-148), 1.5pt white .96 stroke, shadow black .38 blur 5 offset (0,-2) (130-132).
- "Rick" badge: pill 45x23, radius 11.5, fill white .09 at .94 alpha = ~#171717, stroke white .22 0.7pt, dot (0.64, 0.65, 1.0) = #A3A6FF 4pt, text 10pt semibold white (154-160).
- Controls HUD: NSVisualEffectView `.hudWindow` material, `.behindWindow`, radius 16, 340x72 (36-41). Label 12 semibold: "Rick · <App>" (line 99). Hint 10pt secondaryLabel: "Move mouse to take over · ⌃⌥Esc to stop" (45-47). Stop = default rounded NSButton, red tint (`.systemRed`), 54pt wide (54, 63). Placed at top-right of the display's visible frame: x = maxX-356, y = maxY-88 (101).

### 1f. System colors / materials
[V] Rick uses almost no system color names in the notch. The ones present:
- `.primary` / `.secondary` foreground on the glass pill and buttons (NotchComposer.swift:193-196, 249). On forced-dark these resolve to white ~ #FFFFFF / white at ~60% [I: exact system values are not in the repo].
- Placeholder: `.foregroundStyle(.secondary)` on "Ask Rick…" (NotchComposer.swift:193).
- Native `.glassEffect(.regular)` Liquid Glass (macOS 27) for: notch body (NotchSurface.swift:102), compact handle (NotchView.swift:261), all pills/buttons/sheets via rickGlass (NotchSurface.swift:63), settings tab pill (SettingsTabBar.swift:55).
- Default macOS controls in Settings: bordered Buttons, Picker menus, ProgressView, TextEditor, confirmationDialog, alert. Their colors are system dark, not tokens.
- Allow button: `.borderedProminent` tinted accent (#4D8CFF) or warning (#FFBF4D) (PillContent.swift:320-321).

## 2. Typography

All SF Pro (system font, `Font.system`). No custom font file. Only one monospaced token. [V] Theme.swift:57-75
| token | size / weight | where |
|---|---|---|
| rickGreeting | 26 medium | greeting, About title |
| rickTitle | 15 semibold | attach sheet icon |
| rickBody | 13 regular | user bubble, composer field, markdown body, settings body, search field, buttons in composer (13 semibold) |
| rickRow | 12 medium | section/row titles, tab labels, hints, empty-state title, approval tool name |
| rickRowEmphasis | 12 semibold | history back chevron |
| rickCaption | 11 regular | tool rows, secondary info, errors, thinking text |
| rickCaptionMedium | 11 medium | pill text, Stop, Latest, Continue, hover icons |
| rickFootnote | 10 regular | notes, durations, notes under controls, badges |
| rickGlyph | 10 semibold | small SF Symbols in pills |
| rickIcon | 22 regular | settings card icon (apple.intelligence) |
| rickMono | 11 monospaced | MCP JSON editor only |
| rickClose | 9 semibold | x on failure pill |
| rickTabGlyph | 14 medium | settings tab icons |
Literal sizes bypassing tokens [V]: 8 bold (chip x, HomeView.swift:613), 8 semibold (disclosure chevron, :682), 9 semibold (attach x, AttachCard.swift:198), 22 light (empty-state glyph, Theme.swift:170).
Markdown [V] MarkdownTheme.swift: body 13 / text primary; code 12 monospaced; strong semibold; link rickLink; H1 17 bold margins 8/4; H2 15 semibold 6/3; H3 14 semibold 4/2; code block 12 mono, padding 8, rickSurface fill, radius 8, margins 6/6, horizontal scroll; paragraph relativeLineSpacing 0.28em, bottom margin 10; list item margins 2/2; blockquote: 8pt left padding with 2pt bar in rickSurfaceActive.
Line spacing elsewhere: system default (not set). Numbers use `.monospacedDigit()` (times, counts, durations, greeting date).
Section header: 11 semibold uppercase, tracking 0.5, tertiary (Theme.swift:201-206).
CSS mapping [I]: use `-apple-system, "SF Pro Text"`; 13px is the base. macOS SF at 13pt; do not scale up for desktop mockups.

## 3. Spacing, radii, borders, shadows, glass

### 3a. Spacing [V] Theme.swift:115-123
xxs 4, xs 6, sm 8, md 12, lg 16, xl 24, xxl 32.
Fixed sizes [V] Theme.swift:126-137: tab 36 high, tab gap 2, problem dot 7, switch track 40x24 inset 2 (thumb 20), editor 90, editorTall 135.
Liquid [V] Theme.swift:141-146: mergeDistance 20, apartGap 26, homeScale 0.72.

### 3b. Radii [V] Theme.swift:104-112
chip 6, control 8, inset 10, card 12, panel 20, attach 26, pill 100 (capsule). All `.continuous` (squircle) in the notch UI. Notch shape radii: see section 4.

### 3c. Borders
- Hairline: 1pt white .10 (rickStroke). On user bubble (HomeView.swift:377), history cards (HistoryView.swift:382), settings tab track (SettingsTabBar.swift:63), switch track (RickToggleStyle.swift:38).
- Dashed: 2pt dash 6 radius 12 inset 6, tertiary, for window drop target (HomeView.swift:81). 1.5pt dash 5 radius 12 in attach drop zone, tertiary, primary when targeted (AttachCard.swift:226).
- Glass rim, drawn by Rick [V] NotchSurface.swift:71-81: fill gradient white .14 at top to clear at 50% height; 2pt stroke gradient top to bottom with stops (0: white .55, .2: .12, .6: .04, 1: .30); clipped to the shape, blend mode plusLighter. Since stroke is centered then clipped, visible inner rim is ~1pt [I].

### 3d. Shadows [V]
- Notch: black .7, radius 8, y offset 2 (radius/4); on only when open or hovered (Theme.swift:25-27, NotchView.swift:98-101).
- Glass pills and buttons: black .18, radius 8, y 3 (NotchSurface.swift:64).
- Attention glow: warning at .5 alpha, radius 10 around notch (NotchView.swift:110).
- Cursor: see 1e.

### 3e. Materials, blur, glass
[V] Everything glass is native `glassEffect(.regular)` plus Rick's own black .5 scrim, rim, and 18/8/3 shadow (NotchSurface.swift:17-66). Interactive buttons use `.regular.interactive()`.
[V] Tint: pass `tint` to rickGlass; replaces black scrim with the tint color (send button = accent).
[V] Reduce Transparency swaps every glass for a solid fill + stroke.
[V] Content blur: sheet content blurs 6pt to 0 while revealing (AttachCard.swift:170, 272). Goo effect blur radius 10, alphaThreshold .5 (NotchComposer.swift:380, 421-422).
[I] HTML approximation for glass: `background: rgba(0,0,0,.5); backdrop-filter: blur(24px) saturate(1.6); border-radius: 20px; box-shadow: 0 3px 8px rgba(0,0,0,.18), inset 0 1px 0 rgba(255,255,255,.35), inset 0 -1px 0 rgba(255,255,255,.15);` plus a `linear-gradient(rgba(255,255,255,.14), transparent 50%)` overlay. Native Liquid Glass lensing cannot be reproduced; the README states it only shows lensing for a key window and the panel is rarely key (README line 24; NotchSurface.swift:11-16), so the real look is mostly dark scrim + rim.

## 4. Layout, notch geometry, window

### 4a. Shape [V] App/Notch/NotchShape.swift:3-60
Path in a W x H frame, t = top radius, b = bottom radius:
```
M 0,0
Q t,0  t,t          top-left flare (curves INWARD, body starts at x=t)
L t,H-b
Q t,H  t+b,H        bottom-left
L W-t-b,H
Q W-t,H  W-t,H-b    bottom-right
L W-t,t
Q W-t,0  W,0        top-right flare
L 0,0 Z
```
So the visible body is W-2t wide, and the top corners flare outward like a macOS notch skirt. Closed radii (t=6, b=14); open (t=20, b=26) (Theme.swift:30-32).
```
 0,0 ____________________ W,0
     \                  /      <- flare radius t
      |                |
      |    body W-2t   |
      \________________/      <- bottom radius b
```

### 4b. Closed notch [V]
- Size = physical notch: width = screen.width - auxiliaryTopLeft - auxiliaryTopRight + 4; height = safeAreaInsets.top (NotchViewModel.swift:212-219). Runtime values; exact points are not in the repo.
- No-notch fallback width 185, height max(30, menubar height - 1); fallback constant 185x32 (Theme.swift:9, NotchViewModel.swift:217).
- Fill: pure black, gradient hidden when closed (NotchSurface.swift:117).
- Hover: after 0.28s opens; compact handle 0.65s (NotchView.swift:104). Closed hover scales the shape up by hoverLift = 4pt of width, anchored top, and shows the shadow (Theme.swift:29, NotchView.swift:30-32).
- Compact external-fullscreen handle: 48x6 glass capsule with a 28x2 capsule inside colored secondary (.65), primary on hover, accent when voice, warning when approval waiting (NotchVisibilityPolicy.swift:7, NotchView.swift:254-267).

### 4c. Open panel sizes [V] NotchViewModel.swift:68-78 (screen width w, height h)
| tab | width | height |
|---|---|---|
| Home | clamp(0.32w, 480, 560) | fit content: (body + notchHeight + 24), floor = notchHeight + 52, max = visible height - (10 + trayHeight + 22) |
| History | clamp(0.40w, 540, 680) | clamp(0.34h, 240, 400) |
| Settings | clamp(0.40w, 560, 700) | clamp(0.48h, 380, 560) |
Worked example [I: assumes a 1512x982 point screen, not verified]: Home 484 wide, History 605x334, Settings 605x471.
Home body default (greeting) = 190pt (HomeView.swift:48). Body height grows with reply, quantized to 4 device pixels, animated with `panel` (NotchView.swift:309-315). Panel remembers its height across launches via UserDefaults key `rick.homeBodyHeight` (NotchViewModel.swift:57, 189).
Content padding inside open body: horizontal 34, top 8, bottom 16 (NotchView.swift:117). Header height = closed notch height; header HStack: [Home][History] with 16 gap, then a blank of notchWidth + 28 (camera reserve), then Settings in a 76pt-wide trailing frame; top padding 2 (NotchView.swift:273-282). Header icons: SF Symbol 13 medium, 30x26 hit area, selected = white on rickSurfaceHover chip radius 6, unselected tertiary (NotchView.swift:283-297). Shortcuts Cmd+1/2/3.
Tabs: message (Chat), clock.arrow.circlepath (History), gearshape (Settings) (NotchViewModel.swift:12).

### 4d. Window behavior [V]
- NSPanel subclass: floating, non-opaque, clear, no shadow, not movable, level = mainMenu + 3 (above menu bar), joins all Spaces, full-screen auxiliary, stationary (NotchWindow.swift:13-33).
- Canvas is fixed, top-centered, large enough for the tallest tab + tray + shadow padding 22 each side; only the clip shape animates (NotchViewModel.swift:94-107; NotchView.swift comments 84-85).
- Keyboard captured only while open (`canBecomeKey` = keyboardCaptureAllowed); non-activating, first click accepted (NotchWindow.swift:41-66). Auto-opened notch never takes keyboard.
- Drops anywhere on the notch attach files (NotchView.swift:143-152).
- Esc order: close attach sheet, cancel voice, deny approval on Home, else close panel (NotchView.swift:160-164).
- Auto-open on answer (default on), auto-close 5s after reply unless pointer inside, draft, or approval pending (README line 24; NotchAutoOpen.swift:19-20).
- Multi-display: each display gets its own panel; pill shows on every closed display except while another display's panel is open (README line 23).

### 4e. Composer tray geometry [V]
- Pill (open): top = panel bottom + 10 (trayGap). Closed floating pill: notch bottom + 28 (dropGap). (Theme.swift:18, 43)
- Whole composer width = min(homeWidth - 2*20 - 24, 504) (PillState.swift:92-94). For a 484 panel that is 420; for 560 it is 496.
- Composer = [36pt circle +] 6 [pill] 6 [36pt circle mic/send]. Pill width = total - 2*(36+6). Pill min 36 tall, grows to 3 lines of 13pt text (NotchComposer.swift:195-197). Tray reserve height 84 (Theme.swift:21).
- Attach sheet max height 360 (Theme.swift:23).

## 5. Components (structure, states, styling)

### 5a. Transcript model [V]
README line 21 and HomeView.swift:16-24: Home shows ONLY Rick's latest reply (the sent message is not shown), a reply that failed with no answer keeps the user message visible. Scrolling up reveals earlier turns and the user messages; the panel grows taller while browsing (max = display limit). A pill "Latest" returns. Streaming grows the panel, glides on one curve.
Scroll edges masked: top 10pt fade from 20% black, bottom 8pt fade to 20% (HomeView.swift:143-151). History uses 12/12 fades (HistoryView.swift:288-296). Row spacing 12 (md). No timestamps, no avatars, no names, no per-message chrome in the transcript.

### 5b. User message (bubble) [V] HomeView.swift:357-384
Right-aligned, min 40pt leading spacer, text 13 primary, padding 12 h / 8 v, RoundedRectangle radius 12 continuous, fill rickSurfaceActive (white .15), inside stroke 1pt rickStroke. Images above: 44x44 thumbnails radius 6, 4pt gap, right aligned. Context menu: Copy.

### 5c. Rick message (NO bubble) [V] HomeView.swift:385-426
Left, full width, no background/avatar/name. Stack spacing 6: [Thinking disclosure] [parts: markdown text or finished tool rows] [stream status space] [footer note]. Markdown 13pt per section 2. Text selectable. Context menu: Copy, "Try again" (latest reply only).
Order notes: a running tool step is not in the list; the pill shows it. It joins the list after it finishes with a `reveal` motion (HomeView.swift:405, 413).

### 5d. Thinking disclosure [V] HomeView.swift:631-697
Collapsed by default. Label: brain icon 10 + title 11 medium + chevron.right 8 semibold, all tertiary. Title: "Thinking…" while streaming and no text; "Thought for Ns" if >= 0.5s; else "Thought process". Expanded: 11pt tertiary scrollable, max height 160, padding-top 4, fades in (opacity), chevron rotates 90 with micro animation.

### 5e. Tool activity rows (finished steps) [V] HomeView.swift:494-563
One line, spacing 6: [status icon 11] [name 11 medium] [argument tertiary, middle-truncated, flexible] [duration 10 mono digits, tertiary, e.g. "1.2s"] [chevron.right 10 semibold rotating 90 on expand]. All base 11 secondary.
Status icon / tint: running `progress.indicator` secondary with variableColor.iterative; done `checkmark.circle` success; failed `xmark.circle` error; denied `hand.raised` warning. Expanded: argument then result, 11 secondary (result tinted by status), selectable, 2pt spacing. Row transition: opacity + 6pt rise.
Tool vocabulary [V] WorkingStatus.swift:17-39 (title / SF Symbol):
shell "Running a command" terminal; files "Working with files" folder; web "Searching the web" or "Reading a page" globe; calendar "Checking your calendar" calendar; reminders "Checking reminders" checklist; apps "Checking your apps" square.grid.2x2; shortcuts "Running a shortcut" square.stack.3d.up; mail "Working with mail" envelope; messages "Working with messages" message; contacts "Looking up contacts" person.crop.circle; clipboard "Using the clipboard" doc.on.clipboard; notify "Sending a notification" bell; computer/act "Using your Mac" cursorarrow.rays; observe "Reviewing your screen" eye; browser "Using the browser" safari; verify "Checking the result" checkmark.circle; delegate "Delegating" person.2; read_skill "Reading a skill" book; MCP "Calling a tool" puzzlepiece.extension; default "Working" sparkles. Detail appended as "Title: detail", detail truncated to 36 chars with an ellipsis. Thinking = "Thinking" sparkles, Writing = "Writing answer" pencil.

### 5f. Reply endings and notes [V] HomeView.swift:345-353, 566-592
Footnote 10, tertiary (error = rickError), hierarchical SF symbol, padding-top 2, optional "Retry" 10 semibold secondary.
- "Stopped" stop.circle
- "Interrupted before the reply finished" exclamationmark.circle
- "Reply cut off at the length limit. Ask Rick to continue or raise the reply budget in Settings." scissors
- failed(error) exclamationmark.triangle.fill + Retry

### 5g. Error banner and context notice [V] HomeView.swift:225-284
Under transcript, above tray. Notice: info.circle label 10 secondary. Error: row padding 12/8, radius 10, fill rickError .12; triangle label 11 error up to 2 lines; "Retry" 11 semibold primary; x 10 bold in 20pt tap circle. Animated opacity + move from bottom.

### 5h. Attachment chips (composing) [V] HomeView.swift:594-628
Horizontal scroll, 6 gap. Capsule fill rickSurface, padding leading 8 / trailing 2 / vertical 4, 4pt inner gap; thumbnail 22 radius 6 or doc.text 10; filename 11 max 120 wide; x 8 bold in 20pt circle; secondary. Insert: scale .5 + 8pt offset + fade; remove: fade.
Drop overlay on transcript: dashed rounded rect + "Drop to attach" 12 medium secondary (HomeView.swift:78-86).

### 5i. The one pill (composer and every status) [V] NotchComposer.swift, PillContent.swift, PillState.swift
One glass container whose content and size change per state. Glass shape = RoundedRectangle radius 20 continuous (min height 36 so effectively a capsule when one line) (NotchComposer.swift:187-189). Content is primary text (white), only icons carry state colors. Padding row: leading 16, trailing 16 (or 6 if Stop present), vertical 8.
```
 composer:  ( + )  [ Ask Rick…                    ]  ( mic | arrow.up )
             36     pill (grows to 3 lines)           36
 thinking:  [ sparkles Thinking (shimmer)    | stop.fill Stop ]
 working:   [ terminal Running a command: ls | stop.fill Stop ]
 writing:   [ pencil Writing answer (shimmer)| stop.fill Stop ]
 latest:    [ arrow.down Latest | stop.fill Stop (while running) ]
 continue:  [ arrow.uturn.left Continue ]
 failure:   [ triangle(red) Couldn’t finish   Retry   x ]
 done:      [ checkmark.circle.fill(green) Done ]
 notice:    [ exclamationmark.circle(amber) Didn't catch that. ]
 listening: [ ||||||||| 8 accent bars ]  (+ Stop for click dictation)
 preparing: [ Getting ready… / Preparing speech model N% | Stop ]
 approval:  full-width card (see 5k)
```
States resolved by priority: voice, approval, scrolled-up Latest, running reply, then Home composer or failure, History continue/hidden, Settings hidden (PillState.swift:63-86).
Composer details [V]: field `Ask Rick…` (prompt, secondary), 13pt, padding h16 v8, 1 to 3 lines then scrolls; Return sends, Shift+Return newline. Buttons: SF Symbol 13 semibold in 36pt circle, interactive glass; "+" = `plus` "Attach files"; trailing = `mic.fill` "Dictate" when no text, else `arrow.up` "Send message" with accent-tinted glass; disabled = 35% opacity. Hover help: "Click to dictate, or hold <key>".
Stop button [V] PillContent.swift:115-130: stop.fill 10 semibold (pulses) + "Stop" 11 medium, padding 8/12/8, in-pill (not a separate glass), press scale .94.
Shimmer [V] ShimmerText.swift:10-48: text primary; a faint band (clear to black .14 to clear, width max(44, 50% of text)) sweeps left to right over 1.6s period, 30fps, shared clock, static under Reduce Motion, 0.22s cross-fade on text change.
Hug rules [V] README line 19: the pill is measured on a hidden copy, hugs its content up to composer width, text truncates with tail ellipsis only at that width. A new tool label waits 120ms of quiet before the pill resizes (Motion.swift:53).
Closed notch: the same pill floats 28pt below the notch, "pulled out of the notch as black liquid" (section 7).

### 5j. Attach sheet [V] AttachCard.swift:87-288
The "+" circle's glass morphs into a rounded rect (radius 26 continuous) pinned at the "+" top-left, spanning composer width, up to 360 tall (scrolls beyond). Padding 16, section spacing 12.
- Header: "Attach files" 12 medium secondary left; close x (9 semibold, 20pt circle, fill rickSurface) right.
- Drop zone: padding 16, dashed 1.5pt (dash 5) radius 12 tertiary (primary when targeted); icon arrow.down.doc 15 semibold; "Drop files or images" 12 medium; "Choose files" capsule fill rickSurfaceActive padding 12/6, 12 medium primary.
- Footnote: "Images up to 20 MB, text up to 200 KB" 10 tertiary.
- Picked files: AttachmentChip list, 6 gap.
- Error text 11 error: "Couldn’t read X. Attach an image or a UTF-8 text file."
- "Add" bubble: accent-tinted glass capsule, height 48, horizontal padding 22, text 13 semibold; buds out from the sheet's bottom-right corner (beside it if room, else below), 26pt apart. Appears only when there are picks.
Reduce Motion cross-fades.

### 5k. Approval prompts [V] PillContent.swift:215-327, NotchView.swift:228-252
Same glass pill stretched to composer width, padding 12, spacing 8. Header: hand.raised.fill (accent, or warning if high risk) + tool name 12 medium (MCP shown "MCP", else capitalized) + action 11 primary + spacer + "High risk" (triangle.fill, 10 semibold warning) + "1/N" 10 mono digits. Headline 13 primary. Detail box: 11 primary (monospaced if high risk), padding 8, radius 8 continuous, fill black .30, selectable. Buttons (control size small): "Deny" (Esc), then optional "Always allow", then "Allow" (borderedProminent, tint accent or warning; Return only for low risk; high risk click only). Buttons stack vertically if too narrow. Allow is 50% opacity and disabled while arming (350ms after previous answer, plus arming for high risk). Scrolls inside available height.
Attention badge when no pill can show it: warning capsule under notch (offset 6), hand.raised.fill 10 bold black + count, pulse, scale .4 entry; plus notch warning glow (NotchView.swift:235-252).
Copy: "Rick needs your approval", "Allow Rick to control <App> for this task?" (README line 140).

### 5l. Settings [V] SettingsView.swift, SettingsTabBar.swift, RickToggleStyle.swift
Tab bar: capsule track (fill rickSurface + 1pt stroke, padding 2), 7 icon cells 36x36 with gap 2: slider.horizontal.3 General; cpu Models; mic Voice; lock.shield Permissions; puzzlepiece.extension Extensions; checklist Agent tasks; info.circle About. Selected cell widens to show its label (12 medium) and a native glass capsule pill slides to it, leading edge first then trailing 60ms later (edgeLag). Icon 14 medium; selected primary, unselected secondary. Problem dot: 7pt warning circle on icon (Models flagged if a download failed). Arrow keys move selection.
Page: vertical scroll, 13pt body, 12 spacing, page slide 24pt + fade (reveal delayed .14, spring .5).
- Row/card: padding 12 (or 8), radius 12 (or 10 inset, 8 for editors), fill rickSurface (Theme.swift:152).
- Toggle: label left, switch right. Track 40x24 capsule, on = rickAccent, off = rickSurfaceActive + 1pt stroke; thumb white 20pt; thumb stretches when moving (two-edge spring), disabled .5 opacity.
- Pickers: stock macOS menu pickers ("New conversation after", "Reply token budget", "Chat model", "Key"). Not custom.
- Notes: 10 tertiary or secondary.
- Section header: uppercase 11 semibold tracking .5 tertiary, optional blue text action 11.
- Models card: apple.intelligence icon 22 accent + model name 12 medium + status (success/warn) + detail 11 secondary + footnotes. Model row cards: radius 10, name 11 semibold, status 10 colored ("Built in", "Not downloaded", "Downloading 42%", "Ready", "Loaded") with numericText transition, size/ability line 10 secondary, `ProgressView(value:)` linear, Download / Cancel / Delete… buttons.
- Models available [V] ModelCatalog.swift:39-44: "Apple on-device model", "Gemma 4 E2B", "Gemma 4 E4B".
- Permissions rows: icon (checkmark.circle.fill success / triangle warning), title 12 medium, "Allowed"/"Not allowed" 11 colored, detail 10 secondary, buttons "Allow…" and "Open Settings".
- Extensions: skills list with toggles + trash; MCP connections list with toggle, Test, trash, "stdio · MCP 2025-11-25" line, status dots (circle.fill small) configured/connected/missing/disabled/error; JSON editor 11 mono.

### 5m. Model picker
[V] There is no model picker in the chat surface. Model choice is Settings > Models > "Chat model" Picker (SettingsView.swift:282-285) plus a banner. The only model status in chat is `core.modelStatus` shown via RickEmptyState when Apple Intelligence is unavailable (NotchView.swift:303-307) with "Apple Intelligence" blue action. So a mockup of an in-chat model picker would be a NEW component, not a Rick pattern.

### 5n. Session list (History) [V] HistoryView.swift, HistoryRows.swift
Top: "New Chat" row button (square.and.pencil + label 12 medium, padding 12, radius 12, fill rickSurface, Cmd+N). Then search field (magnifyingglass 11 tertiary, 13pt field, clear xmark.circle.fill, padding 12/8, radius 12, fill rickSurface; "Search conversations"; 250ms debounce). List of ConversationCard: title 13 medium primary (single line) (or "Conversation"/preview), optional snippet 11 secondary 2 lines with matched words white 11 semibold, meta line 10 mono digits tertiary "Nov 1, 2026 at 3:12 AM · 14 messages", chevron.right 10 semibold; padding 12, radius 12 continuous, fill surface (hover surfaceHover) + 1pt stroke; hover reveals pencil/trash icons (24pt hit); context menu Continue in Home / Rename… / Delete. Detail: back chevron (26pt circle, rickSurface), title 13 medium + date 10, then the SAME MessageRow list, date dividers 10 tertiary centered. Open detail swaps in the pill "Continue" (arrow.uturn.left). Rename = system alert; Delete = confirmationDialog "Delete “title”?". Empty: RickEmptyState clock.arrow.circlepath "No conversations yet" / magnifyingglass "No matches".

### 5o. Greeting / empty state [V] HomeView.swift:288-321, Theme.swift:159-193
Centered: "Good morning|afternoon|evening|night, <first name>." (26 medium white; hour bands 0-4 night, 5-11 morning, 12-16 afternoon, else evening), date line 12 medium mono digits secondary (format weekday wide, month abbreviated, day, hour, minute, e.g. "Sunday, Nov 1, 3:55 AM"), hint "Ask anything, or drop a file to attach" 11 tertiary. Spacing 8. RickEmptyState: 22 light SF Symbol tertiary, title 12 medium secondary, message 11 tertiary max 320 wide centered, optional blue link action 12 medium.

### 5p. Word-fade streaming text effect [V] WordFade.swift, WordPacer.swift, Motion.swift:11-12
Mechanism: reply words are PACED by WordPacer then glyph-faded.
- Pace: 30 words/sec base; +2 words/sec per word of backlog beyond 24; final flush within 0.3s; a bold/code/link span is released whole (max span 12 words); Han/kana count as one word each (WordPacer.swift:9-14).
- Each glyph fades opacity 0 to 1 over 0.22s with ease-out quad (1-(1-t)^2), and rises 2pt (starts 2pt low, settles up) (WordFade.swift:53-56, 150-154; Motion.swift:11-12).
- Neighbouring glyphs in one arrival start 6ms apart, squeezed so an arrival never staggers beyond 0.3s total (WordFade.swift:18-19, 14).
- An arrival larger than 240 glyphs animates only the newest 240; text beyond 5000 glyphs stops fading (WordFade.swift:21, 23).
- Under Reduce Motion nothing fades.
HTML recipe [I]: wrap each word/char in a span with `animation: wf .22s cubic-bezier(.25,.46,.45,.94) both; animation-delay: calc(i * 6ms)`, `@keyframes wf { from { opacity:0; transform: translateY(2px) } to { opacity:1; transform:none } }`, reveal ~30 words/s.

### 5q. Voice UI [V] ListeningView.swift, README line 45
Dictation uses the pill only; nothing you say is shown. Waveform: 8 capsules, 3pt wide, 4pt gaps (width 52), max height 16, centered, mirrored layout, each rests as a 3pt dot, rises with attack .7, falls .2 per 60Hz frame, accent .95 alpha while listening (.5 otherwise). Bands 100Hz to 6kHz log. Hold-to-talk key configurable (Settings > Voice). Click dictation adds Stop pill part "Stop and send". Preparing text "Getting ready…" or "Preparing speech model N%" with Stop "Cancel dictation". Notices (amber icon, 3s): "Didn't catch that.", "Rick is busy. Try again in a moment.", "Couldn't send. Your words are in the composer." (VoiceController.swift:57, 88, 90). Closed notch: the pill drops out of the notch as liquid (500ms), retracts in 400ms.

### 5r. Computer-use task UI [V]
In-app: Home shows the Using-your-Mac pill (`cursorarrow.rays` + "Using your Mac: <detail>") and finished steps as tool rows. Approvals are the 5k card with "Allow Rick to control <App> for this task?". Settings > Agent tasks (AgentTasksView.swift): section header "AGENT TASKS" with "Refresh", intro footnote, empty state checklist "No saved agent tasks yet", then DisclosureGroup cards (rickCard): goal 12 medium (2 lines) + status 11 ("Running", "Completed with end-state evidence" success-colored, "Interrupted <em dash> review before resuming", "Needs review <em dash> completion unconfirmed", "Stopped", "Failed"); expanded shows goal 13, progress 11 secondary, "Completion review: ..." success/warn, "Worker report" 11 semibold, "Attempt N · Updated <date>" 10 tertiary, and button "Resume with fresh observation". Polls every 3s while visible. Outside the app: the overlay in 1e (agent cursor + HUD + Stop). Emergency stop: Ctrl+Option+Esc.

## 6. Icons
All SF Symbols, no custom assets [V]. Inventory:
Navigation: message, clock.arrow.circlepath, gearshape. Composer: plus, mic.fill, arrow.up, stop.fill, arrow.down, arrow.uturn.left, xmark, xmark.circle.fill. Status: sparkles, pencil, checkmark.circle(.fill), exclamationmark.triangle.fill, exclamationmark.circle, hand.raised(.fill), info.circle, stop.circle, scissors, brain, chevron.right, chevron.left, progress.indicator, xmark.circle, circle.fill. Content: photo, doc.text, arrow.down.doc, square.and.pencil, magnifyingglass, pencil, trash, bubble.left, bubble.left.and.text.bubble.right, checklist, puzzlepiece.extension, cpu, lock.shield, slider.horizontal.3, apple.intelligence. Tools: terminal, folder, globe, calendar, square.grid.2x2, square.stack.3d.up, envelope, message, person.crop.circle, doc.on.clipboard, bell, cursorarrow.rays, eye, safari, person.2, book.
Effects used [V]: `.symbolEffect(.pulse)` (Stop, badge), `.variableColor.iterative` (running tool), `.contentTransition(.symbolEffect(.replace))` (mic to send, status icon swaps).
Custom marks [V]: only the AppKit-drawn Rick cursor arrow (indigo-blue gradient) and "Rick" badge, DesktopOverlay.swift:118-162. There is no logo.

## 7. Motion [V] App/Views/Motion.swift
| name | value | use |
|---|---|---|
| panel | `.smooth(duration: 0.36)` | open/close, tab resize, tray follow |
| content | easeInOut 0.22 | opacity changes |
| micro | `.snappy(duration: 0.16)` | hover, small toggles, press |
| press / release / snap | micro | button press scale .94 |
| morph | spring(0.4, bounce .2) | card size/form, settings tab bar |
| reveal | spring(0.5, bounce .2) + 0.14 delay | stage in |
| dismiss | spring(0.3, bounce .08) | stage out |
| budOut | spring(0.62, bounce .22) | bubble leaves parent (attachments, badge) |
| budHome | spring(0.5, bounce 0) | bubble returns |
| Reduce Motion | easeOut 0.2 (or easeInOut .15) substitute for each |
Pill clock: content fade-out 0.09s, then shape+buttons spring 0.25s bounce .12, fade-in the last 0.12s; total 0.34s. Label settle 120ms. Edge lag 0.06s for stretching pills.
Drop out of the notch (closed pill): linear clock 0.5s drop, 0.4s retract; position follows a Hermite spline with knots (progress, travel, slope): (0,0,0) (.3,.1,.5) (.5,.65,2.4) (.72,.86,1) (.8,1,2.2) (.86,1.045,0) (1,1,0); neck of 40pt thins; black blur 10 alphaThreshold .5; pill stretch up to +20% height and -5% width, squash on overshoot; black to glass between progress .72 and .95; content fades in .88 to 1; pill starts 0.45 of the notch width and grows to full width between .6 and .8 (NotchComposer.swift:280-324, 374-440; Motion.swift:81-91).
Panel open: height-fit follows `panel` curve; hover delay .28s. Shimmer 1.6s. Word fade .22s. Waveform 60fps. Status minimum hold 500ms (ChatStore.swift:68).
CSS mapping [I]: `.smooth` is a critically damped spring with no overshoot; approximate with `cubic-bezier(.22,1,.36,1)` 360ms. Bounce springs: use `cubic-bezier(.34,1.3,.64,1)` at stated durations, or a CSS `linear()` spring easing.

## 8. Voice and copy tone [V from strings]
Plain, first-person-light, lower-drama, short sentences, sentence case, no exclamation marks, no emoji, no jargon in primary UI. Status phrases are present-progressive actions ("Checking your calendar", "Reading a page", "Using your Mac"). Errors are blunt and recoverable ("Couldn’t finish", "Couldn’t send. Your words are in the composer.", "Rick is busy. Try again in a moment."). Settings footnotes are long and explanatory (privacy, local inference: "AI inference runs on this Mac. Rick has no cloud model, API key, or provider account."). Ellipsis character "…" for ongoing or opens-a-dialog. Greeting is personal with name. Placeholder "Ask Rick…". Empty hint "Ask anything, or drop a file to attach". Accessibility labels: "Open Rick", "Message to Rick", "Attach files", "Add to message", "Dismiss error".
Writing rule worth following in mockups: first-person only in hint text; Rick speaks in plain declaratives; no "Sorry".

## 9. Inconsistencies and gaps
1. No brand assets: no logo, no app icon (pbxproj names AppIcon, nothing on disk), menu bar title is text "Rick". Mockups need an invented mark; mark it as placeholder.
2. Two accent blues: UI accent #4D8CFF vs the computer-use overlay indigo #6E6BFF to #3B3DB8 (DesktopOverlay.swift:123-148). Also Stop in HUD is system red while in-notch Stop is white primary.
3. Dark-only: tokens are white-opacity values and hardcode `.preferredColorScheme(.dark)`. No light palette, no per-appearance tokens. The Settings uses stock macOS controls that will not match the custom glass and white-alpha cards (bordered buttons, Picker menus, ProgressView, TextEditor, alerts).
4. Token bypass: literal font sizes 8/9/22 (HomeView.swift:613, 682; AttachCard.swift:198; Theme.swift:170), literal frames (30x26 tabs, 28x2 handle, 44 and 22 thumbnails, 20 and 24 and 26 hit circles, 76 settings slot, padding 34), and mixed card paddings (12 vs 8) and radii (card 12 vs inset 10 vs control 8) with no rule that picks between them.
5. Tertiary vs secondary text nearly identical (.65 vs .58); hierarchy is carried by size and weight more than color.
6. Em dashes in shipped UI strings: AgentTasksView.swift:68-69 ("Interrupted — review before resuming", "Needs review — completion unconfirmed"). Your global rule forbids em dashes. Apostrophes are mixed: straight in "Didn't catch that." and "Couldn't send..." (VoiceController.swift:88, 90) vs curly in "Couldn’t finish" (PillState.swift:45) and "Couldn’t read" (AttachCard.swift:55).
7. Missing from the system: no elevation scale (three ad hoc shadows), no line-height tokens, no icon-size scale, no breakpoint or iPhone variants, no light mode, no timestamps/avatars/sender labels in chat, no inline code-block copy button, no message actions beyond a context menu (Copy, Try again), no in-chat model picker, no streaming "stop generating" other than the pill's Stop, no empty-state illustration.
8. Rendering truth: glass is native Liquid Glass; HTML cannot match its lensing. Real appearance depends on wallpaper (README line 24). Without a screenshot you cannot calibrate it. Ask the owner to capture 3 screenshots (closed notch, open Home with reply, pill with approval) over a bright and a dark wallpaper before locking mockup glass values.
9. Docs vs behavior: the README states the pill holds status 500ms after a run ends (README line 19); code constant is `minimumWorking = .milliseconds(500)` (ChatStore.swift:68). Fine. But README line 21 says user message is hidden from the transcript by default; a mockup showing a chat-style alternating thread would contradict the real model.
10. Voice section in README describes accent-blue waveform, matches code.

## 10. CSS token block for HTML artboards [I: derived 1:1 from the values above]
```css
:root{
  --err:#FF7373; --ok:#66D980; --warn:#FFBF4D; --accent:#4D8CFF; --link:#66B3FF;
  --surface:rgba(255,255,255,.08); --surface-hover:rgba(255,255,255,.13);
  --surface-active:rgba(255,255,255,.15); --stroke:rgba(255,255,255,.10);
  --t1:rgba(255,255,255,.92); --t2:rgba(255,255,255,.65); --t3:rgba(255,255,255,.58);
  --code:#D9E6FF;
  --r-chip:6px; --r-control:8px; --r-inset:10px; --r-card:12px; --r-panel:20px; --r-attach:26px;
  --s-xxs:4px; --s-xs:6px; --s-sm:8px; --s-md:12px; --s-lg:16px; --s-xl:24px; --s-xxl:32px;
  --f-greeting:500 26px; --f-title:600 15px; --f-body:400 13px; --f-row:500 12px;
  --f-caption:400 11px; --f-cap-med:500 11px; --f-foot:400 10px;
  --notch-shadow:0 2px 8px rgba(0,0,0,.7); --glass-shadow:0 3px 8px rgba(0,0,0,.18);
  font-family:-apple-system,"SF Pro Text",system-ui,sans-serif;
}
.notch-body{background:linear-gradient(#000 0,#000 32px,rgba(0,0,0,.88) calc(32px + 20%),rgba(0,0,0,.52) calc(32px + 58%),rgba(0,0,0,.12) 100%);
  /* glass under it: backdrop-filter blur; clip with the SVG path in section 4a, t=20,b=26 open, t=6,b=14 closed */}
.bubble-user{padding:8px 12px;border-radius:12px;background:var(--surface-active);border:1px solid var(--stroke);color:var(--t1);font:var(--f-body)}
.reply{color:var(--t1);font:var(--f-body);line-height:1.28} /* no background */
.pill{border-radius:20px;min-height:36px;padding:8px 16px;background:rgba(0,0,0,.5);backdrop-filter:blur(24px) saturate(1.6)}
```

---------------------------------------------------------------------------

# PART 2: swift-chat

Location: /Users/yashwanthreddy/Desktop/Project-RICK/Ref/swift-chat-main. 48 files.

## 2.1 What is actually in the folder [V]
| item | path | facts |
|---|---|---|
| Source | Sources/SwiftChat/SwiftChat.swift, Sources/UnionChatWrapper/UnionChatWrapper.swift | each is ONE line: `@_exported import UnionChat`. No UI source. |
| Package manifest | Package.swift | tools 6.1, `platforms: [.iOS(.v18)]` only (so no macOS). Products SwiftChat and UnionChat (wrapper). `.binaryTarget(name: "UnionChatBinary", url: "https://github.com/unionst/swift-chat/releases/download/1.0.12/UnionChat.xcframework.zip", checksum: "3a130ef7...13aa89")`. |
| The binary | NOT in the folder | `find / -iname '*UnionChat*'` found only the wrapper directory. The xcframework downloads at resolve time. Nothing here can be inspected for symbols or private behavior. |
| License | LICENSE | custom "Swift Chat License", version 1.0 (September 2026 per text), Union Street Studios, LLC. Not OSI. |
| README | README.md (24 KB) | full public API tables, assistant-style section. |
| Agent docs | llms.txt, skills/swift-chat/SKILL.md, context7.json | same API; llms.txt has the "Assistant style" paragraph. |
| Docs link | unionst.com/swiftchat/llms-full.txt, swiftipedia.org | referenced only, not in folder. |
| Screenshots | assets/chat-dark.png, chat-light.png (1206x2622), swift-chat.png (820x959), swift-chat.gif (480x1044, animated, I did not play it) | all show the default Messages style. None shows the assistant style. |
| Demo app | Examples/SwiftChatDemo (XcodeGen project.yml, 7 screens, depends on package from 1.0.7) | Swift source for demos; AgentDemo.swift is the assistant example. Assets: AppIcon, Ben.jpg, empty AccentColor. |
So the prior audit ("closed binary") is correct: the package is a thin wrapper around a remotely downloaded binary xcframework.

## 2.2 Look and structure [V from README/screenshots]
Screenshots (default style): iMessage-faithful. Dark: near-black background, incoming bubbles dark gray (~#1C1C1E-like) with tails, outgoing bubbles tinted (demo uses an orange-red brand tint) with tails, centered gray system line ("Screenshot was shared"), a header avatar with name capsule ("Booster >") floating over a gradient fade at top, bottom input bar = rounded capsule "Message" with mic icon on right, glass look, large type (~19pt feel). Light: same with white/gray. swift-chat.png: blue outgoing bubbles, gray incoming, avatar header "Alex".
Structure [V README]: a single `Chat` view backed by a UIKit collection view; message list from any RandomAccessCollection of Identifiable; each row `Message(text, role:, timestamp:)` + modifiers; roles `.me` right bubble, `.user(id:displayName:)` left bubble, `.system` centered gray no bubble; built-in input bar (text, dictation mic, plus menu with camera/photos/files, async send); keyboard interactive dismissal; typing indicators; delivery states; tapbacks; replies/threads; pagination; scroll-to-bottom button; empty view; header; haptics; Dynamic Type; dark mode; iOS 26 glass look.
Markdown: only in assistant style (headings, bullet/numbered lists, bold/italic, links, block quotes, code blocks, rules), 19pt default.
Streaming [V README "Assistant style"]: append one message and rewrite its text as tokens arrive; row grows in place; each new word fades in; nothing above moves; no timestamp separators. Demo streams 40ms per word (Assistant.swift, stream()).
Attachments [V]: `MessageMedia.image(url:width:height:blurhash:)` (https, file, data URLs), `.file(url:name:size:mimeType:)` rendered as Quick Look thumbnail bubble; several images draw as a collage; video/audio/location/poll declared but NOT drawn (host draws via `messageAttachment {}`); picked video still arrives in onChatSend.

## 2.3 API exposed [V README tables]
Chat modifiers: chatInputPlaceholder, chatInputCapabilities([.camera,.photoLibrary,.files,.videoLibrary]), chatCameraPresented, onChatSend{text,media}, onChatTypingChanged, onChatInputTextChanged, chatInitialInputText, chatMainThreadWatchdog, chatTypingIndicators, chatHeader, chatEmptyView, chatAutoscrollBehavior, chatLoadsOlderMessages, chatHasOlderMessages, onChatScrollEdge, onMessagesEvictable, chatMessageContextMenu, onChatMessageTap, onChatFileTap, chatSenderInfo, chatStyle(.messages|.assistant), chatTypingStatus, chatInputBarHeight (40 default, 46 assistant), chatInputControlTint (send button fill; label color in assistant), chatBubbleStyle(any ShapeStyle), chatBubbleTailsHidden, chatInputBarTint, chatHapticsDisabled, chatPaginationAnimated, onChatReply. Message modifiers: messageStatus, messageMedia, messageReactions, messageAttachment{}, messageHeader{}, messageFooter{}, messageAvatar{}, messageStyle(.default|.plain), font, contextMenu, contentVersion, messageReply. Types: ChatRole, ChatDeliveryStatus, ChatContextMenuItem, ChatHeader, ChatGroupAvatar. Accessibility ids: chat.send, chat.dictate, chat.attach, chat.attach.camera/photos/files.
Not documented as customizable [I, from absence in the tables]: bubble corner radius, bubble stroke, text color, assistant text color, word-fade duration/rise, spinner style, input bar internals (cannot replace; SKILL.md says do not add your own safeAreaInset input bar), Stop button, approval UI, model picker.

## 2.4 Can Rick's iOS app depend on it?
License [V LICENSE]: free for any number of apps INCLUDING commercial, on any supported Apple platform; may ship only embedded inside your app; no redistribution standalone or inside another SDK/framework/developer tool; no decompiling or reverse engineering; no removing notices; cannot be used to build a competing general-purpose chat SDK or hosted chat service. Terminates automatically on breach. Source is available only by separate confidential agreement (hello@unionst.com).
Answer: Yes, as a dependency in an iOS app, under that license. The Rick iPhone app is an app, not a chat SDK, so it fits. Constraints:
- iOS 18+ only; Xcode 26.1+ (Swift 6.2 interface) [V]. The macOS notch app cannot use it (Package.swift has only .iOS). Rick macOS targets macOS 27 [V project.yml].
- Closed binary: you cannot audit it, patch it, or fork it. This clashes with the local-only, auditable ethos in Rick's README [I]; network/telemetry behavior of the binary cannot be determined from this folder. It does load remote images over https and caches them to disk, per README "network images are cached on disk".
- Its UI would replace Rick's custom pieces (WordFade, Markdown theme, pill, shimmer) on iPhone rather than reuse Rick code [I].
- The repo itself is also not safe to vendor into Rick for redistribution; only reference it via SPM (do not copy the binary into another SDK).
So: both options are open. Use as dependency is allowed; visual inspiration is also fine. Cannot be determined from the folder: whether the binary contains analytics, the exact corner radii/colors/fonts of the shipped views, the llms-full.txt reference contents.

## 2.5 Can bubbles be removed for the assistant only?
Yes, by design [V]:
- `.chatStyle(.assistant)`: "Replies are drawn as bare text across the full width, with no bubble, tail, or avatar column"; own messages KEEP bubbles (gray with dark text, recolorable with `chatBubbleStyle`) (README Assistant style; llms.txt "Assistant style"; context7.json rule; Examples/.../Demos/AgentDemo.swift:13-14, 25).
- Per-message override: `Message(...).messageStyle(.plain)` gives bare text, `.default` gives bubble; "A message that sets its own messageStyle keeps that style" (README Messages table; Assistant section last sentence of the style paragraph).
- Related: `chatBubbleTailsHidden(true)`, `chatBubbleStyle(Color.white.opacity(0.15))` to match Rick's user bubble fill (any ShapeStyle).
Example matching Rick's model [V from AgentDemo + README, adapted by me]:
```swift
Chat(thread.messages, typingUsers: thread.thinking ? [Assistant.role] : []) { m in
    Message(m.text, role: m.role, timestamp: m.sentAt)
}
.chatStyle(.assistant)            // reply bare, user bubble kept
.chatTypingStatus(thread.status)  // "Searching" style status beside ring spinner
.chatInputPlaceholder("Ask Rick…")
.chatInputBarHeight(46)
.chatInputControlTint(.primary)
.chatBubbleStyle(Color.white.opacity(0.15))
.onChatSend { text, _ in await thread.send(text) }
```
Tool rows, approvals: use `messageAttachment { }` (drawn bare, full width; AgentDemo ResultCard is the pattern, radius 28, rounded 44pt number). Approval card and Stop have no built-in slot [I]; they would need to be overlays/headers outside the Chat view.
Fit with Rick's real model [I]: swift-chat's assistant style is "question rises to top, reply streams below, reader scrolls to the rest". Rick's Home shows only the latest reply and hides the question, so it is a different transcript model; swift-chat cannot hide the user message [I; no such modifier listed].
What cannot be determined: the bubble corner radius/stroke or the exact gray in assistant style (no assistant-style screenshot exists), and whether the typing ring can be restyled.

## 2.6 Faber's iOS app (brief) [V]
/Users/yashwanthreddy/Desktop/Faber/Mobile (SwiftUI iPhone companion). It has its OWN chat UI and does not use swift-chat (no reference in project.yml, no package). Files: Mobile/Views/ChatView.swift (374 lines, Transcript, LineRow, LineRow user bubble `.tint.opacity(0.18)` radius 18 at line 251), ChatComposer.swift (504: field `.fill.tertiary` radius 22, min 44 high, `.glass` and `.glassProminent` buttons, slash-command list), ChatCards.swift (ToolRow, ThoughtRow, question cards `.fill.quaternary` radius 12-14), MarkdownView.swift, TurnMenu.swift, Theme/Theme.swift (state colors faberOK #45d483/#15803d etc., all else system colors). Worth noting for Rick iPhone: it is the nearest in-house reference for a native iOS 26 glass chat built without a third-party package, and it already has tool, thought and approval cards. Not examined in depth.

## 2.7 Visual direction for an iPhone translation of Rick [I: my inference]
Carries over (evidence in parentheses):
- Assistant text bare, user in a soft translucent bubble (HomeView.swift:357-426; matches swift-chat assistant style).
- Dark-first, white-alpha surfaces over dark; semantic colors and one blue accent (Theme.swift).
- Latest-reply-first transcript, with a "Latest" pill and status in a pill rather than chat chrome (README line 21, PillState.swift).
- One dynamic glass pill as composer and status surface: [+] [text] [mic/send], 6pt gaps, circular glass buttons, Stop inside the pill, Done/Thinking/Working labels with shimmer (NotchComposer.swift, PillContent.swift). Map to bottom-docked glass pill; enlarge 36pt buttons to 44pt for touch.
- Notch black-to-glass body: on iPhone the Dynamic Island or notch could host the same "black liquid drops out into a pill" idea for status and approvals when the app is closed or backgrounded; a Live Activity analogue [speculation].
- Tool rows (icon, verb, middle-truncated argument, duration, chevron) and approval card (hand.raised.fill, High risk, Deny/Allow) (HomeView.swift:494-563, PillContent.swift:215-327). They scale well to phone width as is.
- Word-fade streaming (0.22s, 2pt rise, ~30 wps) (WordFade.swift).
- Settings tab-capsule with sliding glass could become a bottom tab bar or a segmented control (SettingsTabBar.swift).
- Voice waveform 8 bars in the pill; hold-to-talk becomes press-and-hold on the mic.
- Plain, calm copy tone.
Does not carry over: hover-to-open, menu bar item, window drop targets, Cmd shortcuts, 13pt base type (phone body should be 16 to 17pt, captions 12 to 13), fixed 480 to 700pt panels (use full width with 16 pt gutters), top-flared notch silhouette as the main container (becomes full-screen sheet; keep the radius language 20/26 for cards and sheets), Reduce-Transparency solid fallback colors stay useful.
Open decisions for the owner: dark-only or dual theme (Rick has no light palette); app icon and logo (none exist); use swift-chat vs a custom SwiftUI chat like Faber's (swift-chat gives free keyboard, scroll and attach handling but locks Rick's pill, word fade and look).
